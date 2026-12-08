"""Builds this fork's release of Path of Building (PoE1) with the MCP server: a portable zip and an installer.

Run from the repository root (Python 3.10+), in this order:

    python .github/mcp_release.py prepare --version 2.69.0-mcp.1 --repo owner/name
    python .github/mcp_release.py package --branch master --out PoB.zip
    python .github/mcp_release.py verify PoB.zip --version 2.69.0-mcp.1 --repo owner/name --branch master
    python .github/mcp_release.py installer PoB.zip --version 2.69.0-mcp.1 --repo owner/name --out Setup.exe
    python .github/mcp_release.py verify-installer Setup.exe --zip PoB.zip

`prepare` rewrites manifest.xml (new hashes, the version, and download URLs that point at this
fork instead of upstream). `package` lays the files listed in manifest.xml out as an installed
copy, flat in the zip's root, with a manifest that names the branch installs update from.
`verify` checks the zip the way Path of Building's update check would read it.
`installer` builds a Windows installer (.github/mcp_installer.nsi) holding the zip's files, and
`verify-installer` checks that it holds exactly those. Both need makensis, wrestool (icoutils) and
7z, as on Ubuntu: `apt-get install nsis icoutils 7zip`.
Used by .github/workflows/mcp-release.yml.
"""

import argparse
import configparser
import hashlib
import pathlib
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as Et
import zipfile

UPSTREAM_URL = "https://raw.githubusercontent.com/PathOfBuildingCommunity/PathOfBuilding/"
PLATFORM = "win32"
# Shipped with an install but left out of manifest.xml by manifest.cfg, so never updated:
# Update.exe applies updates of runtime files, and needs msvcr100.dll.
RUNTIME_EXTRAS = ["Update.exe", "msvcr100.dll"]
# Must be in every release: the program, its updater and the MCP server.
REQUIRED = [
    "Path of Building.exe",
    "Launch.lua",
    "UpdateCheck.lua",
    "UpdateApply.lua",
    "Update.exe",
    "manifest.xml",
    "Modules/McpServer.lua",
    "Modules/McpHttp.lua",
    "Modules/McpProtocol.lua",
    "Modules/McpTools.lua",
]
# Never in a release: tests, docs, the data exporter, the repository's builds folder.
FORBIDDEN_PREFIXES = ["spec/", "docs/", "Export/", "Builds/", ".github/"]
INSTALLER_SCRIPT = pathlib.Path(__file__).with_name("mcp_installer.nsi")
# Added by the installer: makes the program keep user data in Documents, not in its own folder.
INSTALLED_MARKER = "installed.cfg"
# Written by the installer itself (WriteUninstaller in mcp_installer.nsi).
UNINSTALLER = "Uninstall.exe"
# Made in an install's folder by the program, so removed with it.
GENERATED_DIRS = ["Update"]
GENERATED_FILES = ["first.run", "imgui.ini", "SimpleGraphic.cfg", "SimpleGraphic.log", "poe_api_response.json"]


def fork_url(repo: str) -> str:
    return f"https://raw.githubusercontent.com/{repo}/"


def updater_hash_matches(data: bytes, sha1: str) -> bool:
    """Same test as UpdateCheck.lua: the file as is, or with LF turned into CRLF."""
    return sha1 in (
        hashlib.sha1(data).hexdigest(),
        hashlib.sha1(data.replace(b"\n", b"\r\n")).hexdigest(),
    )


def part_paths() -> dict[str, pathlib.Path]:
    config = configparser.ConfigParser()
    config.read("manifest.cfg")
    return {part: pathlib.Path(config[part]["path"]) for part in config.sections()}


def prepare(version: str, repo: str) -> None:
    sys.path.insert(0, str(pathlib.Path().absolute()))
    import update_manifest

    update_manifest.create_manifest(version, replace=True)
    manifest = pathlib.Path("manifest.xml")
    text = manifest.read_text(encoding="utf-8")
    if UPSTREAM_URL not in text:
        sys.exit("manifest.xml has no upstream download URL to replace")
    manifest.write_text(text.replace(UPSTREAM_URL, fork_url(repo)), encoding="utf-8")


def package(branch: str, out: str) -> None:
    paths = part_paths()
    tree = Et.parse("manifest.xml")
    root = tree.getroot()
    entries: dict[str, pathlib.Path] = {}
    for node in root.iter("File"):
        name = node.get("name")
        source = paths[node.get("part")] / name
        dest = name.replace("{space}", " ")
        if dest in entries:
            sys.exit(f"two files would be packed as '{dest}'")
        entries[dest] = source
    for name in RUNTIME_EXTRAS:
        entries[name] = paths["runtime"] / name

    version = root.find("Version")
    version.set("branch", branch)
    version.set("platform", PLATFORM)
    Et.indent(tree, "\t")
    manifest = Et.tostring(root, encoding="UTF-8", xml_declaration=True)

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for dest in sorted(entries):
            zf.writestr(_entry(dest), entries[dest].read_bytes())
        zf.writestr(_entry("manifest.xml"), manifest)
    print(f"Packed {len(entries) + 1} files into {out}")


def _entry(name: str) -> zipfile.ZipInfo:
    info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = 0o644 << 16
    return info


def verify(path: str, version: str, repo: str, branch: str) -> None:
    errors: list[str] = []
    with zipfile.ZipFile(path) as zf:
        names = set(zf.namelist())
        root = Et.fromstring(zf.read("manifest.xml"))
        ver = root.find("Version")
        expected = {"number": version, "branch": branch, "platform": PLATFORM}
        for key, value in expected.items():
            if ver is None or ver.get(key) != value:
                errors.append(f"manifest Version {key} is not '{value}'")
        for source in root.iter("Source"):
            if not source.get("url", "").startswith(fork_url(repo) + "{branch}/"):
                errors.append(f"manifest Source '{source.get('part')}' does not download from {repo}")
        files = {node.get("name"): node.get("sha1") for node in root.iter("File")}
        for name, sha1 in files.items():
            dest = name.replace("{space}", " ")
            if dest not in names:
                errors.append(f"'{dest}' is in the manifest but not in the zip")
            elif not updater_hash_matches(zf.read(dest), sha1):
                errors.append(f"'{dest}' does not match its hash in the manifest")
        for name in REQUIRED:
            if name not in names:
                errors.append(f"'{name}' is missing")
        for name in names:
            if any(name.startswith(prefix) for prefix in FORBIDDEN_PREFIXES):
                errors.append(f"'{name}' should not be shipped")

    # What installs will download from the release branch must be what the zip holds,
    # so a fresh install finds no update.
    branch_root = Et.parse("manifest.xml").getroot()
    branch_files = {node.get("name"): node.get("sha1") for node in branch_root.iter("File")}
    if branch_files != files:
        errors.append("the zip's manifest lists other files than the release branch's manifest.xml")
    if branch_root.find("Version").get("number") != version:
        errors.append("the release branch's manifest.xml has another version")

    if errors:
        sys.exit("Release check failed:\n  " + "\n  ".join(errors))
    print(f"{path}: {len(files)} files match the manifest; updates come from {repo} ({branch})")


def file_version(version: str) -> str:
    """2.69.0-mcp.1 as the four numbers Windows file properties take: 2.69.0.1."""
    match = re.fullmatch(r"(\d+\.\d+\.\d+)-mcp\.(\d+)", version)
    if not match:
        sys.exit(f"'{version}' is not a version like 2.69.0-mcp.1")
    return f"{match[1]}.{match[2]}"


def _nsis(text: str) -> str:
    return text.replace("$", "$$")


def installer(zip_path: str, version: str, repo: str, out: str) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        files = tmp / "files"
        with zipfile.ZipFile(zip_path) as zf:
            names = zf.namelist()
            zf.extractall(files)
        (files / INSTALLED_MARKER).write_bytes(b"")

        icon = tmp / "icon.ico"
        with icon.open("wb") as f:
            subprocess.run(["wrestool", "--extract", "--type=14", str(files / "Path of Building.exe")], stdout=f, check=True)
        if icon.stat().st_size == 0:
            sys.exit("found no icon in Path of Building.exe")

        # What an upgrade replaces and the uninstaller removes: the program's own top-level files
        # and folders, never the whole install folder.
        top = {pathlib.PurePosixPath(name).parts[0] for name in names} | {INSTALLED_MARKER}
        lines = ["!macro RemoveProgramFiles"]
        for name in sorted(top | set(GENERATED_DIRS) | set(GENERATED_FILES)):
            if name in GENERATED_DIRS or (files / name).is_dir():
                lines.append(f'\tRMDir /r "$INSTDIR\\{_nsis(name)}"')
            else:
                lines.append(f'\tDelete "$INSTDIR\\{_nsis(name)}"')
        lines.append("!macroend")
        program = tmp / "program.nsh"
        program.write_text("\n".join(lines) + "\n", encoding="utf-8")

        defines = {
            "VERSION": version,
            "FILEVERSION": file_version(version),
            "REPO": repo,
            "PUBLISHER": repo.split("/")[0],
            "FILES": str(files),
            "PROGRAM": str(program),
            "ICON": str(icon),
            "OUTFILE": str(pathlib.Path(out).absolute()),
        }
        command = ["makensis", "-V2", "-INPUTCHARSET", "UTF8"]
        command += [f"-D{key}={value}" for key, value in defines.items()]
        subprocess.run(command + [str(INSTALLER_SCRIPT)], check=True)
    print(f"Built {out} from {len(names)} files of {zip_path}")


def verify_installer(path: str, zip_path: str) -> None:
    listing = subprocess.run(["7z", "l", "-slt", "-ba", path], capture_output=True, text=True, check=True).stdout
    packed = set()
    for line in listing.splitlines():
        if line.startswith("Path = "):
            name = line[len("Path = "):].replace("\\", "/")
            if name.startswith("$PLUGINSDIR/") or name.startswith("$R0"):
                continue
            packed.add(name)
    # The uninstaller is written at install time (WriteUninstaller), not packed: some 7-Zip builds list it,
    # others (Debian's 7zip 26.00, on the release runner) do not, so it is not checked either way.
    packed.discard(UNINSTALLER)
    with zipfile.ZipFile(zip_path) as zf:
        expected = {name for name in zf.namelist() if not name.endswith("/")} | {INSTALLED_MARKER}
    errors = [f"'{name}' is in the zip but not in the installer" for name in sorted(expected - packed)]
    errors += [f"'{name}' is in the installer but not in the zip" for name in sorted(packed - expected)]
    if errors:
        sys.exit("Installer check failed:\n  " + "\n  ".join(errors))
    print(f"{path}: holds the {len(expected) - 1} files of {zip_path} and {INSTALLED_MARKER}")


def cli() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("prepare", help="rewrite manifest.xml for a release")
    p.add_argument("--version", required=True)
    p.add_argument("--repo", required=True, help="owner/name of the repository installs update from")
    p = commands.add_parser("package", help="build the portable zip")
    p.add_argument("--branch", required=True, help="branch installs update from")
    p.add_argument("--out", required=True)
    p = commands.add_parser("verify", help="check the portable zip")
    p.add_argument("zip")
    p.add_argument("--version", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--branch", required=True)
    p = commands.add_parser("installer", help="build the Windows installer from the portable zip")
    p.add_argument("zip")
    p.add_argument("--version", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--out", required=True)
    p = commands.add_parser("verify-installer", help="check the installer holds the portable zip's files")
    p.add_argument("installer")
    p.add_argument("--zip", required=True)
    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.version, args.repo)
    elif args.command == "package":
        package(args.branch, args.out)
    elif args.command == "verify":
        verify(args.zip, args.version, args.repo, args.branch)
    elif args.command == "installer":
        installer(args.zip, args.version, args.repo, args.out)
    else:
        verify_installer(args.installer, args.zip)


if __name__ == "__main__":
    cli()
