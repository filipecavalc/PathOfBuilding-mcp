; Windows installer for this fork's Path of Building (PoE1) with the MCP server.
; Built by `python .github/mcp_release.py installer` (see there), which passes:
;   VERSION      release version, e.g. 2.69.0-mcp.1
;   FILEVERSION  the same as four numbers, e.g. 2.69.0.1
;   REPO         owner/name of the repository installs update from
;   PUBLISHER    the repository's owner
;   FILES        folder holding the portable zip's files plus installed.cfg
;   PROGRAM      include file defining the RemoveProgramFiles macro (the program's own files and folders)
;   ICON         the program's icon
;   OUTFILE      the installer to write
;
; It installs for the current user only, under its own name, folder, shortcuts and uninstall entry, so an official
; Path of Building on the same computer is never touched. installed.cfg makes the program keep user data in
; Documents\Path of Building, next to the official one's: builds are shared, settings are not (Settings-MCP.xml).

Unicode true
ManifestDPIAware true
SetCompressor /SOLID lzma
RequestExecutionLevel user

!define APP_NAME "Path of Building (MCP)"
!define EXE "Path of Building.exe"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}"
!define DOCS_URL "https://github.com/${REPO}/blob/feature/mcp-server/docs/mcp.md"

!include MUI2.nsh
!include LogicLib.nsh
!include FileFunc.nsh
!include StrFunc.nsh
${StrLoc}
!include "${PROGRAM}"

Name "${APP_NAME}"
OutFile "${OUTFILE}"
InstallDir "$APPDATA\${APP_NAME}"
InstallDirRegKey HKCU "${UNINSTALL_KEY}" "InstallLocation"
BrandingText "${APP_NAME} ${VERSION}"

VIProductVersion "${FILEVERSION}"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "FileDescription" "${APP_NAME} Setup"
VIAddVersionKey "CompanyName" "${PUBLISHER}"
VIAddVersionKey "LegalCopyright" "MIT License"

!define MUI_ICON "${ICON}"
!define MUI_UNICON "${ICON}"
!define MUI_ABORTWARNING
!define MUI_COMPONENTSPAGE_NODESC

!define MUI_WELCOMEPAGE_TEXT "This installs ${APP_NAME} ${VERSION}: Path of Building (Path of Exile 1) with a local MCP server, from github.com/${REPO}.$\r$\n$\r$\nIt has its own folder, shortcuts and uninstaller, so an official Path of Building on this computer stays as it is. Both open the same builds folder; each keeps its own settings.$\r$\n$\r$\nIt updates itself from that repository."
!insertmacro MUI_PAGE_WELCOME
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE CheckFolder
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN
!define MUI_FINISHPAGE_RUN_TEXT "Start ${APP_NAME}"
!define MUI_FINISHPAGE_RUN_FUNCTION LaunchProgram
!define MUI_FINISHPAGE_LINK "How to turn the MCP server on"
!define MUI_FINISHPAGE_LINK_LOCATION "${DOCS_URL}#turning-it-on"
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

; Asks to close the program while its exe is in use (open for writing fails), since its files can't be replaced then.
!macro CHECK_NOT_RUNNING UN
Function ${UN}CheckNotRunning
	${If} ${FileExists} "$INSTDIR\${EXE}"
		retry:
		ClearErrors
		FileOpen $0 "$INSTDIR\${EXE}" a
		${If} ${Errors}
			MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "${APP_NAME} is running. Close it and click Retry." /SD IDCANCEL IDRETRY retry
			Abort
		${EndIf}
		FileClose $0
	${EndIf}
FunctionEnd
!macroend
!insertmacro CHECK_NOT_RUNNING ""
!insertmacro CHECK_NOT_RUNNING "un."

; Sets $0 to 1 when $INSTDIR holds another Path of Building: one whose manifest.xml does not update from ${REPO}.
Function IsOtherInstall
	StrCpy $0 0
	${IfNot} ${FileExists} "$INSTDIR\${EXE}"
	${AndIfNot} ${FileExists} "$INSTDIR\Launch.lua"
		Return
	${EndIf}
	StrCpy $0 1
	ClearErrors
	FileOpen $1 "$INSTDIR\manifest.xml" r
	${If} ${Errors}
		Return
	${EndIf}
	${Do}
		ClearErrors
		FileRead $1 $2
		${If} ${Errors}
			${Break}
		${EndIf}
		${StrLoc} $3 $2 "raw.githubusercontent.com/${REPO}/" ">"
		${If} $3 != ""
			StrCpy $0 0
			${Break}
		${EndIf}
	${Loop}
	FileClose $1
FunctionEnd

Function CheckFolder
	Call IsOtherInstall
	${If} $0 == 1
		MessageBox MB_OK|MB_ICONEXCLAMATION "This folder holds another Path of Building, which ${APP_NAME} must not overwrite. Choose a new, empty folder."
		Abort
	${EndIf}
FunctionEnd

Function LaunchProgram
	SetOutPath "$INSTDIR"
	Exec '"$INSTDIR\${EXE}"'
FunctionEnd

Section "-Program"
	SetShellVarContext current
	Call IsOtherInstall
	${If} $0 == 1
		DetailPrint "$INSTDIR holds another Path of Building; choose a new, empty folder."
		SetErrorLevel 2
		Abort
	${EndIf}
	Call CheckNotRunning
	; Replace an earlier version cleanly; user data is not in this folder.
	!insertmacro RemoveProgramFiles
	SetOutPath "$INSTDIR"
	File /r "${FILES}/*"
	WriteUninstaller "$INSTDIR\Uninstall.exe"
	CreateShortcut "$SMPROGRAMS\${APP_NAME}.lnk" "$INSTDIR\${EXE}" "" "$INSTDIR\${EXE}" 0

	WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${APP_NAME}"
	WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
	WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "${PUBLISHER}"
	WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\${EXE}"
	WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
	WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
	WriteRegStr HKCU "${UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
	WriteRegStr HKCU "${UNINSTALL_KEY}" "URLInfoAbout" "https://github.com/${REPO}"
	WriteRegStr HKCU "${UNINSTALL_KEY}" "HelpLink" "${DOCS_URL}"
	WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
	WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
	${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
	WriteRegDWORD HKCU "${UNINSTALL_KEY}" "EstimatedSize" $0
SectionEnd

Section "Desktop shortcut"
	SetShellVarContext current
	SetOutPath "$INSTDIR"
	CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${EXE}" "" "$INSTDIR\${EXE}" 0
SectionEnd

Section "Uninstall"
	SetShellVarContext current
	Call un.CheckNotRunning
	!insertmacro RemoveProgramFiles
	Delete "$INSTDIR\Uninstall.exe"
	; Only if empty: anything left there is not the program's.
	RMDir "$INSTDIR"
	Delete "$SMPROGRAMS\${APP_NAME}.lnk"
	Delete "$DESKTOP\${APP_NAME}.lnk"
	DeleteRegKey HKCU "${UNINSTALL_KEY}"
SectionEnd
