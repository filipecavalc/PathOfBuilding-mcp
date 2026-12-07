local McpProtocol = LoadModule("Modules/McpProtocol")

local PORT = 49290
local TOKEN = "0123456789abcdef0123456789abcdef"

local protocol, tools, C
-- The globals Path of Building's modules see (busted runs specs in an environment of their own).
local G = getfenv(runCallback)
local shotDir, shotPrefix, shots
local saved = { }

-- Send a tools/call; returns a function that gives the response once it arrived.
local function send(name, args)
	local message = { jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = name, arguments = args or McpProtocol.Object() } }
	local response
	protocol:HandleHttp({
		method = "POST",
		path = "/mcp",
		version = "1.1",
		headers = {
			host = "127.0.0.1:" .. PORT,
			authorization = "Bearer " .. TOKEN,
			["content-type"] = "application/json",
		},
		body = McpProtocol.Encode(message),
	}, function(r)
		response = r
	end)
	return function()
		return response
	end
end

-- Run frames as the server does (PoB's frame, then the tools' frame tasks) until the call is answered.
local function await(responseOf)
	local started = os.time()
	while not responseOf() do
		assert.is_true(os.time() - started < 10, "no answer within 10 seconds")
		-- As in main:OnFrame: the server's poll (with the frame tasks) comes before the frame is drawn.
		tools.OnFrame()
		runCallback("OnFrame")
	end
	local body = McpProtocol.Decode(responseOf().body)
	assert.is_nil(body.error)
	return body.result
end

local function capture(args)
	local result = await(send("ui_capture", args))
	if result.isError then
		error("ui_capture failed: " .. tostring(result.content[1].text), 2)
	end
	return result.structuredContent
end

local function captureError(args)
	local result = await(send("ui_capture", args))
	assert.is_true(result.isError, "expected an error from ui_capture")
	return result.content[1].text
end

local function callTool(name, args)
	local result = await(send(name, args))
	assert.is_falsy(result.isError, result.isError and result.content[1].text)
	return result.structuredContent
end

local function u32(n)
	return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

-- What SimpleGraphic's "screenshot png" does at the end of the frame: a PNG of the frame, named after the time.
local function fakeConExecute(cmd)
	if cmd ~= "screenshot png" then
		return
	end
	local width, height = G.GetScreenSize()
	local path = shotDir .. "/" .. C.ScreenshotName(os.time())
	local file = assert(io.open(path, "wb"))
	file:write("\137PNG\r\n\26\n", u32(13), "IHDR", u32(width), u32(height), string.rep("\0", 16))
	file:close()
	table.insert(shots, path)
end

local function sidebarValue(label)
	for _, line in ipairs(callTool("build_stats", { sidebar = true }).sidebar) do
		if line.label == label then
			return line.value
		end
	end
end

describe("MCP ui_capture", function()
	before_each(function()
		main.mcpServer.token = TOKEN
		protocol = main.mcpServer:NewProtocol(PORT)
		tools = main.mcpServer:GetTools()
		C = tools.T.UiCapture
		build.abortSave = true
		while main.popups[1] do
			main:ClosePopup()
		end
		newBuild()
		runCallback("OnFrame")

		local tmp = os.tmpname()
		os.remove(tmp)
		shotDir = tmp:match("^(.*)[/\\]") or "."
		shotPrefix = "uicapture_" .. tmp:match("([^/\\]+)$") .. "_"
		shots = { }
		saved.ScreenshotDir, saved.ScreenshotName, saved.Measure = C.ScreenshotDir, C.ScreenshotName, C.Measure
		saved.ConExecute, saved.GetScreenSize = G.ConExecute, G.GetScreenSize
		saved.GetScreenScale, saved.GetDPI, saved.SetDPI = G.GetScreenScale, G.GetDPIScaleOverridePercent, G.SetDPIScaleOverridePercent
		C.ScreenshotDir = function()
			return shotDir
		end
		C.ScreenshotName = function(time)
			return shotPrefix .. os.date("%m%d%y_%H%M%S", time) .. ".png"
		end
		G.ConExecute = fakeConExecute
		C.lastShotSecond = nil
	end)

	after_each(function()
		C.ScreenshotDir, C.ScreenshotName, C.Measure = saved.ScreenshotDir, saved.ScreenshotName, saved.Measure
		G.ConExecute, G.GetScreenSize = saved.ConExecute, saved.GetScreenSize
		G.GetScreenScale, G.GetDPIScaleOverridePercent, G.SetDPIScaleOverridePercent = saved.GetScreenScale, saved.GetDPI, saved.SetDPI
		for _, path in ipairs(shots) do
			os.remove(path)
		end
		build.abortSave = true
		local popup = main.popups[1]
		while main.popups[1] do
			main:ClosePopup()
		end
		assert.is_nil(popup, popup and ("dialog left open: " .. tostring(popup.title)))
	end)

	describe("arguments", function()
		it("needs 1 to 6 targets on a known panel", function()
			assert.is_truthy(captureError(McpProtocol.Object()):find("targets is required", 1, true))
			assert.is_truthy(captureError({ targets = { } }):find("1 to 6", 1, true))
			assert.is_truthy(captureError({ targets = { { panel = "tree", label = "Total Life" } } }):find("must be one of", 1, true))
			assert.is_truthy(captureError({ targets = { { panel = "sidebar" } } }):find("label is required", 1, true))
			local seven = { }
			for i = 1, 7 do
				seven[i] = { panel = "sidebar", label = "Total Life" }
			end
			assert.is_truthy(captureError({ targets = seven }):find("more than 6", 1, true))
		end)

		it("takes a scale from 100 to 250 only", function()
			local targets = { { panel = "sidebar", label = "Total Life" } }
			assert.is_truthy(captureError({ targets = targets, scale = 99 }):find("at least 100", 1, true))
			assert.is_truthy(captureError({ targets = targets, scale = 300 }):find("at most 250", 1, true))
		end)
	end)

	describe("box math", function()
		local columns = { { x = 170, align = "RIGHT_X" }, { x = 174, align = "LEFT" } }
		local list = {
			{ height = 18, "^7Player:" },
			{ height = 16, "^7Life:", "^x33FF771,234", actorName = "player" },
			{ height = 6 },
			{ height = 16, "^7Mana:", "^755^x808080 (20%)", actorName = "player" },
		}
		local function measure(height, font, text)
			return #text * 7
		end

		it("places values where TextListControl draws them", function()
			C.Measure = measure
			local lines = C.SidebarLines(list, { x = 4, y = 100, width = 300, height = 200, offset = 0, columns = columns })
			assert.are.equals(2, #lines)
			assert.are.equals("Life", lines[1].label)
			assert.are.equals("1,234", lines[1].value)
			-- Value column: viewport left (x + 2) + 174; first value line after the 18-high header.
			assert.are.same({ 180, 120, 180 + 5 * 7, 136 }, lines[1].rect)
			assert.are.equals("55 (20%)", lines[2].value)
			assert.are.same({ 180, 142, 180 + 8 * 7, 158 }, lines[2].rect)
			-- Scrolled down by 10, everything moves up by 10.
			lines = C.SidebarLines(list, { x = 4, y = 100, width = 300, height = 200, offset = 10, columns = columns })
			assert.are.equals(110, lines[1].rect[2])
			assert.are.same({ 6, 102, 286, 298 }, C.SidebarView({ x = 4, y = 100, width = 300, height = 200 }))
		end)

		it("converts to pixels with the screen scale, rounding outwards inside the image", function()
			assert.are.same({ 270, 180, 323, 204 }, C.ToPixels({ 180, 120, 215, 136 }, 1.5, 1920, 1080))
			assert.are.same({ 0, 0, 100, 50 }, C.ToPixels({ -3, -1, 120, 60 }, 1, 100, 50))
		end)

		it("finds the offset that shows the targets, first ones first", function()
			assert.is_nil(C.FitOffset({ { 0, 110, 10, 126 } }, 102, 298, 0))
			assert.are.equals(190, C.FitOffset({ { 0, 300, 10, 316 } }, 102, 298, 0))
			assert.are.equals(10 - 2 - 8, C.FitOffset({ { 0, 100, 10, 116 } }, 102, 298, 10))
			-- Two values too far apart for the view: the first one decides.
			assert.are.equals(400 - 102 - 8, C.FitOffset({ { 0, 400, 10, 416 }, { 0, 900, 10, 916 } }, 102, 298, 0))
		end)

		it("matches labels exactly, then ignoring case, preferring the player's line", function()
			local lines = {
				{ label = "Life", actor = "minion" },
				{ label = "Life", actor = "player" },
				{ label = "Total DPS", actor = "player" },
			}
			assert.are.equals(lines[2], C.FindSidebarLine(lines, "Life"))
			assert.are.equals(lines[3], C.FindSidebarLine(lines, "total dps:"))
			assert.is_nil(C.FindSidebarLine(lines, "Mana"))
		end)
	end)

	describe("capture", function()
		it("boxes side bar values with the value build_stats reports, and changes nothing", function()
			local expected = sidebarValue("Total Life")
			assert.is_truthy(expected)
			local result = capture({ targets = { { panel = "sidebar", label = "Total Life" }, { panel = "sidebar", label = "Total Mana" } } })
			assert.are.equals(shots[1], result.png)
			assert.are.same({ 1920, 1080 }, result.size)
			assert.are.equals(1, result.scale)
			assert.is_true(result.restored)
			assert.are.equals(2, #result.values)
			assert.are.equals("Total Life", result.values[1].label)
			assert.are.equals(expected, result.values[1].value)
			assert.are.equals(sidebarValue("Total Mana"), result.values[2].value)
			local box = result.values[1].box_px
			local statBox = build.controls.statBox
			local x, y = statBox:GetPos()
			assert.are.equals(x + 2 + 174, box[1])
			assert.is_true(box[2] >= y + 2 and box[4] <= 1080 and box[4] - box[2] == 16)
			assert.are.equals(0, #result.not_shown)
			assert.is_false(build.modFlag)
			assert.is_false(build:HasUnsavedChanges() and true or false)
		end)

		it("lists stats it does not draw instead of guessing a box", function()
			local result = capture({ targets = { { panel = "sidebar", label = "Spell Suppression Chance" }, { panel = "sidebar", label = "Total Life" } } })
			assert.are.equals(1, #result.values)
			assert.are.equals(1, #result.not_shown)
			assert.are.equals("Spell Suppression Chance", result.not_shown[1].label)
			assert.is_truthy(result.not_shown[1].reason:find("not shown in the side bar", 1, true))
		end)

		it("scrolls the side bar to a stat below its visible part, then scrolls back", function()
			local statBox = build.controls.statBox
			local height = statBox.height
			statBox.height = 60
			runCallback("OnFrame")
			local box = { x = 0, y = 0, width = 300, height = 60, offset = 0, columns = statBox.columns }
			local lines = C.SidebarLines(statBox.list, box)
			local last = lines[#lines]
			assert.is_true(last.rect[4] > 58, "the last stat should start below the visible part")
			local ok, result = pcall(capture, { targets = { { panel = "sidebar", label = last.label } } })
			statBox.height = height
			assert.is_true(ok, tostring(result))
			assert.are.equals(1, #result.values)
			assert.are.equals(last.value, result.values[1].value)
			local x, y = statBox:GetPos()
			assert.is_true(result.values[1].box_px[2] >= y + 2 and result.values[1].box_px[4] <= y + 58)
			assert.are.equals(0, statBox.controls.scrollBar.offset)
			assert.is_true(result.restored)
		end)

		it("draws at a temporary UI scale without touching the setting", function()
			local percent = 0
			local calls = { }
			G.GetDPIScaleOverridePercent = function()
				return percent
			end
			G.SetDPIScaleOverridePercent = function(value)
				percent = value
				table.insert(calls, value)
			end
			G.GetScreenScale = function()
				return percent > 0 and percent / 100 or 1
			end
			local setting = main.dpiScaleOverridePercent
			local plain = capture({ targets = { { panel = "sidebar", label = "Total Life" } } })
			local scaled = capture({ targets = { { panel = "sidebar", label = "Total Life" } }, scale = 200 })
			assert.are.same({ 200, 0 }, calls)
			assert.are.equals(0, percent)
			assert.are.equals(setting, main.dpiScaleOverridePercent)
			assert.are.equals(2, scaled.scale)
			assert.is_true(scaled.restored)
			-- Every coordinate is doubled; the side bar may sit lower, as the virtual screen is half as tall.
			assert.are.equals(plain.values[1].box_px[1] * 2, scaled.values[1].box_px[1])
			assert.are.equals(32, scaled.values[1].box_px[4] - scaled.values[1].box_px[2])
			assert.are_not.equals(plain.png, scaled.png)
		end)

		it("shows the Calcs tab for a Calcs value, then the tab that was open", function()
			build.viewMode = "TREE"
			local result = capture({ targets = { { panel = "calcs", label = "Spell Suppression" }, { panel = "calcs", label = "Suppression Ch." } } })
			assert.are.equals("TREE", build.viewMode)
			assert.is_true(result.restored)
			assert.are.equals(2, #result.values, result.not_shown[1] and result.not_shown[1].reason)
			assert.are.equals("Spell Suppression", result.values[1].label)
			assert.is_truthy(result.values[1].value:match("^[%d%.]+%%$"))
			local cell = callTool("calcs_breakdown", { stat = "Suppression Ch." }).cell
			assert.are.equals(cell.value, result.values[2].value)
			assert.is_false(build.modFlag)
		end)

		it("reports a Calcs label it cannot find", function()
			local result = capture({ targets = { { panel = "calcs", label = "No Such Cell Anywhere" } } })
			assert.are.equals(0, #result.values)
			assert.is_truthy(result.not_shown[1].reason:find("No Calcs tab cell", 1, true))
		end)
	end)

	describe("refusals", function()
		local targets = { { panel = "sidebar", label = "Total Life" } }

		it("refuses while a dialog is open", function()
			main:OpenMessagePopup("Test", "A dialog")
			local message = captureError({ targets = targets })
			main:ClosePopup()
			assert.is_truthy(message:find("dialog is open", 1, true))
		end)

		it("refuses while the pointer is over the side bar's stats", function()
			build.controls.statBox.hoveredLine = { line = build.controls.statBox.list[1], x = 0, y = 0, width = 300 }
			local message = captureError({ targets = targets })
			build.controls.statBox.hoveredLine = nil
			assert.is_truthy(message:find("pointer is over the side bar", 1, true))
		end)

		it("refuses while the window is minimized", function()
			G.GetScreenSize = function()
				return 0, 0
			end
			assert.is_truthy(captureError({ targets = targets }):find("minimized", 1, true))
		end)

		it("refuses a second capture while one runs", function()
			local first = send("ui_capture", { targets = targets })
			assert.is_nil(first())
			assert.is_truthy(captureError({ targets = targets }):find("still running", 1, true))
			local result = await(first)
			assert.is_falsy(result.isError)
		end)

		it("refuses when the pointer moved onto the stats in the captured frame, and deletes that screenshot", function()
			local statBox = build.controls.statBox
			local draw = statBox.Draw
			statBox.Draw = function(self, ...)
				draw(self, ...)
				self.hoveredLine = { line = self.list[1], x = 0, y = 0, width = 300 }
			end
			-- The first frame runs before the capture starts; hover only from the captured frame on.
			local responseOf = send("ui_capture", { targets = targets })
			local message
			local ok, err = pcall(function()
				local result = await(responseOf)
				message = result.isError and result.content[1].text
			end)
			statBox.Draw = draw
			statBox.hoveredLine = nil
			assert.is_true(ok, tostring(err))
			assert.is_truthy(message and message:find("pointer is over the side bar", 1, true))
			for _, path in ipairs(shots) do
				assert.is_nil(io.open(path, "rb"))
			end
		end)
	end)
end)
