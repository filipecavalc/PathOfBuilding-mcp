-- Installs keep their settings in Settings-MCP.xml next to the official Path of Building's Settings.xml,
-- which the official program rewrites without the MCP server's settings.
describe("MCP settings file", function()
	local saved
	local dir

	local function readFile(name)
		local file = io.open(dir .. name, "rb")
		if not file then
			return nil
		end
		local text = file:read("*a")
		file:close()
		return text
	end

	local function writeFile(name, text)
		local file = assert(io.open(dir .. name, "wb"))
		file:write(text)
		file:close()
	end

	before_each(function()
		saved = { userPath = main.userPath, settingsFile = main.settingsFile, token = main.mcpServer.token }
		-- A unique file name prefix stands in for the user folder
		dir = os.tmpname()
		os.remove(dir)
		dir = dir .. "_"
		os.remove(dir .. "Settings.xml")
		os.remove(dir .. "Settings-MCP.xml")
		main.userPath = dir
	end)

	after_each(function()
		os.remove(dir .. "Settings.xml")
		os.remove(dir .. "Settings-MCP.xml")
		main.userPath = saved.userPath
		main.settingsFile = saved.settingsFile
		main.mcpServer.token = saved.token
	end)

	it("keeps Settings.xml where user data stays in the program's folder", function()
		main.settingsFile = "Settings.xml"
		main.mcpServer.token = "0123456789abcdef0123456789abcdef"
		main:SaveSettings()
		local text = readFile("Settings.xml")
		assert.is_truthy(text)
		assert.is_truthy(text:find("0123456789abcdef0123456789abcdef", 1, true))
		assert.is_nil(readFile("Settings-MCP.xml"))
	end)

	it("saves an install's settings, with the server's, to its own file", function()
		main.settingsFile = "Settings-MCP.xml"
		main.mcpServer.token = "0123456789abcdef0123456789abcdef"
		writeFile("Settings.xml", "official")
		main:SaveSettings()
		assert.are.equals("official", readFile("Settings.xml"))
		assert.is_truthy(readFile("Settings-MCP.xml"):find("0123456789abcdef0123456789abcdef", 1, true))
	end)

	it("starts an install from the official settings once", function()
		main.settingsFile = "Settings-MCP.xml"
		writeFile("Settings.xml", "official")
		main:CopyOfficialSettings()
		assert.are.equals("official", readFile("Settings-MCP.xml"))
		writeFile("Settings.xml", "official, changed later")
		main:CopyOfficialSettings()
		assert.are.equals("official", readFile("Settings-MCP.xml"))
	end)

	it("starts an install without settings when there are no official ones", function()
		main.settingsFile = "Settings-MCP.xml"
		main:CopyOfficialSettings()
		assert.is_nil(readFile("Settings-MCP.xml"))
	end)
end)
