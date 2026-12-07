-- Path of Building
--
-- Module: MCP Tools - Capture
-- ui_capture: a screenshot Path of Building takes of its own window (the
-- renderer's frame, so no other window or the mouse pointer can show in it),
-- with the pixel box of each value asked for. The boxes come from the same
-- formulas that draw the values: TextListControl:Draw for the side bar and
-- CalcSectionControl:DrawContent for the Calcs tab. Nothing in the build or
-- the settings changes; the UI scale, scroll positions and tab a capture uses
-- are put back before it answers.
--
local T = ...

local t_insert = table.insert
local t_concat = table.concat
local s_format = string.format
local m_floor = math.floor
local m_ceil = math.ceil
local m_max = math.max
local m_min = math.min

local C = { }
-- Exposed for the tests.
T.UiCapture = C

C.MAX_TARGETS = 6
-- Frames a scale or tab change needs before the layout on screen uses it: the
-- frame it is made in still lays out with the old virtual screen size.
C.SETTLE_FRAMES = 2
-- Seconds the whole capture may take before it gives up (and restores).
C.TIMEOUT_S = 15
-- Seconds to wait for textures that are still loading.
C.ASYNC_WAIT_S = 5
-- Seconds to wait for the screenshot file after asking for it.
C.FILE_WAIT_S = 3
-- Space kept above a value scrolled into view.
local SCROLL_MARGIN = 8

local PANELS = { sidebar = true, calcs = true }

--- Where SimpleGraphic writes screenshots: CFG_DATAPATH "Screenshots/" relative
--- to the working directory outside Lua, which is the runtime folder.
function C.ScreenshotDir()
	return GetRuntimePath() .. "/SimpleGraphic/Screenshots"
end

--- The file name SimpleGraphic gives a PNG screenshot taken at this time
--- (r_renderer_c::DoScreenshot, "%m%d%y_%H%M%S", local time).
function C.ScreenshotName(time)
	return os.date("%m%d%y_%H%M%S", time) .. ".png"
end

--- Width of text as DrawString draws it, in the UI's logical units.
function C.Measure(height, font, text)
	return DrawStringWidth(height, font, text)
end

local function fileExists(path)
	local file = io.open(path, "rb")
	if file then
		file:close()
		return true
	end
	return false
end

--- Width and height from a PNG file's header, or nil.
function C.PngSize(path)
	local file = io.open(path, "rb")
	if not file then
		return nil
	end
	local head = file:read(24)
	file:close()
	if not head or #head < 24 or head:sub(1, 8) ~= "\137PNG\r\n\26\n" or head:sub(13, 16) ~= "IHDR" then
		return nil
	end
	local function u32(at)
		local a, b, c, d = head:byte(at, at + 3)
		return ((a * 256 + b) * 256 + c) * 256 + d
	end
	return u32(17), u32(21)
end

-- Wall-clock seconds (os.clock counts processor time, which barely moves while the window idles).
local function seconds()
	local ms = GetTime()
	return ms > 0 and ms / 1000 or os.time()
end

local function trim(text)
	return (tostring(text):gsub("^%s+", ""):gsub("%s+$", ""))
end

------------------------------------------------------------------------------
-- Geometry
------------------------------------------------------------------------------

--- A rectangle in logical units ({ left, top, right, bottom }) as pixels of
--- the screenshot: SimpleGraphic multiplies every coordinate by the screen
--- scale (ui_api.cpp, DrawString). Rounded outwards, kept inside the image.
function C.ToPixels(rect, scale, width, height)
	local box = {
		m_floor(rect[1] * scale), m_floor(rect[2] * scale),
		m_ceil(rect[3] * scale), m_ceil(rect[4] * scale),
	}
	box[1], box[2] = m_max(0, box[1]), m_max(0, box[2])
	if width and height then
		box[3], box[4] = m_min(width, box[3]), m_min(height, box[4])
	end
	return box
end

-- The label build_stats reports for a side bar line.
local function sidebarLabel(line)
	return (trim(T.Clean(line[1])):gsub(":$", ""))
end

--- The side bar's lines that have a value, with the rectangle the value is
--- drawn in (logical units, screen positions), as TextListControl:Draw places
--- it: lines start at the top of the viewport (x + 2, y + 2) minus the scroll
--- offset, one after another by their height, and the value column is drawn
--- with DrawString(colX, lineY, align, height, font, text).
--- box: { x, y, width, height, offset, columns }
function C.SidebarLines(list, box)
	local lines = { }
	local column = box.columns[2]
	local lineY = -box.offset
	for index, line in ipairs(list) do
		if line[1] and line[2] then
			local text = StripEscapes(line[2])
			local width = C.Measure(line.height, line.font or "VAR", text)
			local align = line.align or column.align
			local left = box.x + 2 + (line.x or column.x)
			if align == "RIGHT_X" then
				left = left - width
			elseif align == "CENTER_X" then
				left = left - width / 2
			end
			local top = box.y + 2 + lineY
			t_insert(lines, {
				index = index,
				label = sidebarLabel(line),
				value = T.Clean(line[2]),
				actor = line.actorName,
				rect = { left, top, left + width, top + line.height },
			})
		end
		lineY = lineY + line.height
	end
	return lines
end

--- The part of the screen the side bar's text shows in (its SetViewport).
function C.SidebarView(box)
	return { box.x + 2, box.y + 2, box.x + box.width - 18, box.y + box.height - 2 }
end

--- The side bar line a label means: exact first, then ignoring case. A label
--- shown for both the minion and the player means the player's line.
function C.FindSidebarLine(lines, label)
	local wanted = trim(label):gsub(":$", "")
	local matches = { }
	for pass = 1, 2 do
		for _, line in ipairs(lines) do
			if (pass == 1 and line.label == wanted) or (pass == 2 and line.label:lower() == wanted:lower()) then
				t_insert(matches, line)
			end
		end
		if matches[1] then
			break
		end
	end
	if #matches > 1 then
		local players = { }
		for _, line in ipairs(matches) do
			if line.actor == "player" then
				t_insert(players, line)
			end
		end
		if #players == 1 then
			return players[1]
		end
		return nil, s_format("the side bar shows '%s' %d times", wanted, #matches)
	end
	return matches[1]
end

--- The scroll offset that brings rects (screen positions at the current
--- offset) inside [viewTop, viewBottom], or nil when they all show already.
--- When they do not fit together, the first ones that fit win.
function C.FitOffset(rects, viewTop, viewBottom, offset)
	local allShown = true
	for _, rect in ipairs(rects) do
		if rect[2] < viewTop or rect[4] > viewBottom then
			allShown = false
		end
	end
	if allShown then
		return nil
	end
	local minTop, maxBottom
	for _, rect in ipairs(rects) do
		local top, bottom = m_min(minTop or rect[2], rect[2]), m_max(maxBottom or rect[4], rect[4])
		if bottom - top > viewBottom - viewTop then
			break
		end
		minTop, maxBottom = top, bottom
	end
	if not minTop then
		return nil
	end
	local slack = (viewBottom - viewTop) - (maxBottom - minTop)
	return offset + (minTop - viewTop) - m_min(SCROLL_MARGIN, slack)
end

-- The actor the Calcs tab shows.
local function calcsActor(calcsTab)
	return calcsTab.input.showMinion and calcsTab.calcsEnv.minion or calcsTab.calcsEnv.player
end

--- Subsection headers of a Calcs section that show a summary value
--- (CalcSections' "extra"), with the rectangle of that value, as
--- CalcSectionControl:DrawContent draws them: each header 20 high, then its
--- rows of 18 and 2 more after them; a collapsed first subsection hides the rest.
function C.CalcsHeaders(section, actor)
	local headers = { }
	if not section.enabled then
		return headers
	end
	local x, y = section:GetPos()
	local lineY = y
	local primary = true
	for _, subSec in ipairs(section.subSection) do
		if subSec.data.extra then
			local labelX = x + 3
			local left = labelX + C.Measure(16, "VAR BOLD", subSec.label) + 10
			local raw = "^7" .. formatCalcStr(subSec.data.extra, actor)
			local width = C.Measure(16, "VAR", StripEscapes(raw))
			t_insert(headers, {
				subSec = subSec,
				label = T.CalcsText(subSec.label),
				value = T.CalcsText(raw),
				rect = { left, lineY + 3, left + width, lineY + 3 + 16 },
			})
		end
		if subSec.collapsed then
			if primary then
				break
			end
			lineY = lineY + 20
		else
			lineY = lineY + 20
			local rows = 0
			for _, rowData in ipairs(subSec.data) do
				if rowData.enabled then
					rows = rows + 1
					lineY = lineY + 18
				end
			end
			if rows > 0 then
				lineY = lineY + 2
			end
		end
		primary = false
	end
	return headers
end

--- The rectangle of a Calcs cell's value, as DrawContent draws it: inside a
--- viewport at (cellX + 3, cellY, cellW - 4, 18), DrawString(1, 9 - size / 2).
--- Returns nil and why when the tab does not draw it.
function C.CalcsCellRect(calcsTab, cell, actor)
	local section, rowData, colData = cell.sectionControl, cell.rowData, cell.colData
	if section.isOverlay then
		return nil, "its Calcs section is popped out of the tab"
	end
	if not section.enabled then
		return nil, "the Calcs tab does not show this section for this build"
	end
	if not rowData.enabled then
		return nil, "the Calcs tab does not show this row (hidden for this build, or its section is collapsed)"
	end
	if not calcsTab:CheckFlag(colData) or not colData.x then
		return nil, "the Calcs tab does not show this cell for this build"
	end
	local textSize = rowData.textSize or 14
	local raw = "^7" .. formatCalcStr(colData.format, actor, colData)
	local left = colData.x + 4
	local top = colData.y + 9 - textSize / 2
	local width = C.Measure(textSize, "VAR", StripEscapes(raw))
	local rect = { left, top, left + width, top + textSize }
	if rect[3] > colData.x + colData.width - 1 then
		return nil, "the value is wider than its cell and is cut off"
	end
	return rect, nil, T.CalcsText(raw)
end

--- What a Calcs target label means: a subsection header with a summary value
--- (e.g. "Spell Suppression"), else a cell as calcs_breakdown finds it.
local function findCalcsTarget(calcsTab, label)
	local actor = calcsActor(calcsTab)
	local wanted = T.CalcsNormalise(label)
	for _, section in ipairs(calcsTab.sectionList) do
		for _, subSec in ipairs(section.subSection) do
			if subSec.data.extra and T.CalcsNormalise(subSec.label) == wanted then
				if section.isOverlay then
					return nil, "its Calcs section is popped out of the tab"
				end
				for _, header in ipairs(C.CalcsHeaders(section, actor)) do
					if header.subSec == subSec then
						return { label = header.label, value = header.value, rect = header.rect }
					end
				end
				return nil, "the Calcs tab does not show this header (its section is hidden for this build or collapsed)"
			end
		end
	end
	local ok, cell = pcall(T.CalcsFindCell, calcsTab, T.CalcsCells(calcsTab), label)
	if not ok then
		return nil, type(cell) == "table" and cell.mcpFailure or tostring(cell)
	end
	local rect, reason, value = C.CalcsCellRect(calcsTab, cell, actor)
	if not rect then
		return nil, reason
	end
	local name = cell.row .. (cell.column and (" " .. cell.column) or "")
	return { label = name, value = value, rect = rect }
end

------------------------------------------------------------------------------
-- Window state
------------------------------------------------------------------------------

local function sidebarBox(build)
	local statBox = build.controls.statBox
	local x, y = statBox:GetPos()
	local width, height = statBox:GetSize()
	return { x = x, y = y, width = width, height = height, offset = statBox.controls.scrollBar.offset, columns = statBox.columns }
end

local function calcsView(calcsTab)
	return { calcsTab.x, calcsTab.y, calcsTab.x + calcsTab.width, calcsTab.y + calcsTab.height }
end

--- Why the window cannot be captured as it is, or nil.
function C.Refusal(build, needCalcs, calcsDrawn)
	if main.popups[1] then
		return "A dialog is open in Path of Building; ask the user to close it, then try again."
	end
	local width, height = GetScreenSize()
	if not width or not height or width <= 0 or height <= 0 then
		return "The Path of Building window is minimized; ask the user to restore it, then try again."
	end
	if build.controls.statBox.hoveredLine then
		return "The mouse pointer is over the side bar's stats, so Path of Building shows a stat breakdown there; "
			.. "ask the user to move the pointer off the side bar, then try again."
	end
	if build.controls.breakdown.pinned then
		return "A side bar stat breakdown is pinned open in Path of Building; ask the user to click the stat again to close it, then try again."
	end
	if needCalcs then
		if build.calcsTab.displayPinned then
			return "A Calcs tab breakdown is pinned open in Path of Building; ask the user to close it, then try again."
		end
		if calcsDrawn and build.calcsTab.displayData then
			return "The mouse pointer is over a Calcs tab cell, so Path of Building shows its breakdown; "
				.. "ask the user to move the pointer away from the Calcs tab, then try again."
		end
	end
	return nil
end

--- Where each target is drawn now. Returns the targets found ({ panel, label,
--- value, rect, view, index }) and the ones not shown ({ panel, label, reason }).
function C.Layout(build, targets)
	local found, notShown = { }, { }
	local sidebarLines, box, view
	for index, target in ipairs(targets) do
		local entry, reason
		if target.panel == "sidebar" then
			if not sidebarLines then
				box = sidebarBox(build)
				view = C.SidebarView(box)
				sidebarLines = C.SidebarLines(build.controls.statBox.list, box)
			end
			local line
			line, reason = C.FindSidebarLine(sidebarLines, target.label)
			if line then
				entry = { label = line.label, value = line.value, rect = line.rect, view = view }
			elseif not reason then
				reason = "not shown in the side bar (Path of Building hides stats that are 0 or do not apply to this build; "
					.. "the Calcs tab may show it)"
			end
		elseif not build.calcsTab.x or not build.calcsTab.calcsEnv then
			reason = "the Calcs tab has not been laid out yet; try again"
		else
			entry, reason = findCalcsTarget(build.calcsTab, target.label)
			if entry then
				entry.view = calcsView(build.calcsTab)
			end
		end
		if entry then
			entry.panel = target.panel
			entry.index = index
			entry.requested = target.label
			t_insert(found, entry)
		else
			t_insert(notShown, { panel = target.panel, label = target.label, reason = reason })
		end
	end
	return found, notShown
end

--- Scroll the side bar and the Calcs tab so the targets show, if they do not.
--- Returns whether anything scrolled.
function C.ScrollIntoView(build, found)
	local scrolled = false
	local groups = {
		{ panel = "sidebar", scrollBar = build.controls.statBox.controls.scrollBar },
		{ panel = "calcs", scrollBar = build.calcsTab.controls.scrollBar },
	}
	for _, group in ipairs(groups) do
		local rects, view = { }, nil
		for _, entry in ipairs(found) do
			if entry.panel == group.panel then
				t_insert(rects, entry.rect)
				view = entry.view
			end
		end
		if view then
			local offset = C.FitOffset(rects, view[2], view[4], group.scrollBar.offset)
			if offset then
				local before = group.scrollBar.offset
				group.scrollBar:SetOffset(offset)
				scrolled = scrolled or group.scrollBar.offset ~= before
			end
		end
	end
	return scrolled
end

-- Whether a Calcs section popped out of the tab (drawn over everything) covers rect.
local function coveredByOverlay(build, rect)
	for _, pane in ipairs(build.overlayPanes or { }) do
		if pane.isOverlay then
			local left, top = pane.overlayX, pane.overlayY
			local right, bottom = left + pane.width, top + pane:GetOverlayHeight()
			if rect[1] < right and rect[3] > left and rect[2] < bottom and rect[4] > top then
				return true
			end
		end
	end
	return false
end

--- Split the targets found into those fully on screen and those not.
function C.Visible(build, found, notShown)
	local visible = { }
	for _, entry in ipairs(found) do
		local rect, view = entry.rect, entry.view
		if coveredByOverlay(build, rect) then
			t_insert(notShown, { panel = entry.panel, label = entry.requested,
				reason = "a Calcs section popped out of the tab covers it; ask the user to put it back, or capture another stat" })
		elseif rect[2] < view[2] or rect[4] > view[4] then
			t_insert(notShown, { panel = entry.panel, label = entry.requested, reason = entry.panel == "sidebar"
				and "it does not fit in the visible part of the side bar together with the targets before it; capture it separately"
				or "it does not fit on screen together with the targets before it; capture it separately" })
		elseif rect[3] > view[3] then
			t_insert(notShown, { panel = entry.panel, label = entry.requested, reason = entry.panel == "sidebar"
				and "the value is wider than the side bar and is cut off"
				or "the value is beyond the right edge of the window" })
		else
			t_insert(visible, entry)
		end
	end
	return visible, notShown
end

------------------------------------------------------------------------------
-- The tool
------------------------------------------------------------------------------

local active

local function checkTargets(targets)
	if type(targets) ~= "table" or not targets[1] then
		T.Fail("targets needs 1 to %d entries like { panel = \"sidebar\", label = \"Life\" }.", C.MAX_TARGETS)
	end
	if #targets > C.MAX_TARGETS then
		T.Fail("At most %d targets per capture; split them over several captures.", C.MAX_TARGETS)
	end
	local needCalcs = false
	for i, target in ipairs(targets) do
		if type(target) ~= "table" or not PANELS[target.panel] then
			T.Fail("targets[%d].panel must be \"sidebar\" or \"calcs\".", i - 1)
		end
		if type(target.label) ~= "string" or not target.label:match("%S") then
			T.Fail("targets[%d].label must be the stat's label as Path of Building shows it, for example \"Life\".", i - 1)
		end
		needCalcs = needCalcs or target.panel == "calcs"
	end
	return needCalcs
end

T.Tool {
	name = "ui_capture",
	title = "Capture the window with value boxes",
	description = "Takes Path of Building's own screenshot of its window (the frame it renders, so no other window or the "
		.. "mouse pointer can appear in it) and returns the PNG's path with the pixel box of each stat asked for, computed "
		.. "with the same formulas that draw it. targets: up to 6 of { panel: 'sidebar' | 'calcs', label }. Side bar labels "
		.. "are as the side bar shows them, without the colon ('Life', 'Total DPS'); the value is the one build_stats "
		.. "reports. Calcs labels are a row as calcs_breakdown finds it, or a subsection header that shows a total "
		.. "('Spell Suppression'). The side bar or the Calcs tab is scrolled to show a target if needed, and the Calcs tab "
		.. "is shown during the capture if another tab is open; both are put back. scale (100-250) draws the UI larger "
		.. "for the capture only (real glyphs, not an enlarged image), without changing the setting. A stat Path of "
		.. "Building does not draw (the side bar hides stats that are 0) is listed under not_shown with the reason, never "
		.. "given a guessed box. Refused while a dialog is open, the window is minimized, or the mouse pointer is over "
		.. "the stats. Screenshots go to SimpleGraphic/Screenshots in Path of Building's folder; take at most one per "
		.. "second. Nothing in the build or the settings changes.",
	readOnly = true,
	input = {
		targets = {
			type = "array",
			maxItems = C.MAX_TARGETS,
			description = "The stats to box, in order of priority (if they do not fit on screen together, the first ones win).",
			items = {
				type = "object",
				properties = {
					panel = { type = "string", enum = { "sidebar", "calcs" }, description = "Where the stat is: the side bar, or the Calcs tab." },
					label = { type = "string", minLength = 1, maxLength = 200, description = "The stat's label as Path of Building draws it, without the colon." },
				},
				required = { "panel", "label" },
				additionalProperties = false,
			},
		},
		scale = { type = "integer", minimum = 100, maximum = 250, description = "UI scale in percent for this capture only (Options' UI scaling override, not saved)." },
	},
	required = { "targets" },
	run = function(args)
		local build = T.Build()
		if active then
			T.Fail("Another ui_capture is still running; wait for its result, then try again.")
		end
		local needCalcs = checkTargets(args.targets)
		if args.scale and not (GetDPIScaleOverridePercent and SetDPIScaleOverridePercent) then
			T.Fail("This Path of Building runtime cannot change the UI scale; capture without scale.")
		end
		local refusal = C.Refusal(build, needCalcs, build.viewMode == "CALCS")
		if refusal then
			T.Fail(refusal)
		end

		local statBoxScroll = build.controls.statBox.controls.scrollBar
		local calcsScroll = build.calcsTab.controls.scrollBar
		local job = {
			build = build,
			targets = args.targets,
			needCalcs = needCalcs,
			scaleBefore = GetDPIScaleOverridePercent and GetDPIScaleOverridePercent(),
			sidebarOffset = statBoxScroll.offset,
			calcsOffset = calcsScroll.offset,
			viewMode = build.viewMode,
			wait = 0,
			phase = "layout",
		}

		-- Put back what the capture changed, and say whether it all is as before.
		local function restore()
			if job.scaleChanged then
				SetDPIScaleOverridePercent(job.scaleBefore)
			end
			-- Offsets are assigned, not set with SetOffset: its limit is still the capture's layout.
			statBoxScroll.offset = job.sidebarOffset
			calcsScroll.offset = job.calcsOffset
			build.viewMode = job.viewMode
			return (not job.scaleChanged or GetDPIScaleOverridePercent() == job.scaleBefore)
				and statBoxScroll.offset == job.sidebarOffset and calcsScroll.offset == job.calcsOffset
				and build.viewMode == job.viewMode
		end

		active = job
		if args.scale and args.scale ~= job.scaleBefore then
			SetDPIScaleOverridePercent(args.scale)
			job.scaleChanged = true
			job.wait = C.SETTLE_FRAMES
		end
		if needCalcs and build.viewMode ~= "CALCS" then
			build.viewMode = "CALCS"
			job.wait = C.SETTLE_FRAMES
		end

		return T.Defer(function(resolve)
			local started = seconds()
			local function finish(result, message)
				active = nil
				local ok, restored = pcall(restore)
				restored = ok and restored
				if result then
					result.restored = restored
				elseif not restored then
					message = message .. " (Path of Building's UI scale, scroll or tab could not be put back as they were.)"
				end
				resolve(result, message)
				return true
			end
			local function step()
				if T.IsSettled(resolve) then
					-- Answered already (timed out): only put things back.
					active = nil
					pcall(restore)
					return true
				end
				if seconds() - started > C.TIMEOUT_S then
					return finish(nil, s_format("The capture did not finish within %d seconds; try again.", C.TIMEOUT_S))
				end
				if main.mode ~= "BUILD" or main.modes["BUILD"] ~= build or not build.targetVersion then
					return finish(nil, "The build was closed during the capture.")
				end
				if job.wait > 0 then
					job.wait = job.wait - 1
					return false
				end
				if job.phase == "layout" then
					local refusal = C.Refusal(build, job.needCalcs, true)
					if refusal then
						return finish(nil, refusal)
					end
					local found = C.Layout(build, job.targets)
					if not job.scrolled then
						job.scrolled = true
						if C.ScrollIntoView(build, found) then
							-- Let one frame lay out the new scroll positions.
							job.wait = 1
							return false
						end
					end
					if GetAsyncCount() > 0 then
						if seconds() - started > C.ASYNC_WAIT_S then
							return finish(nil, "Path of Building is still loading images; try again in a moment.")
						end
						return false
					end
					-- File names have a resolution of one second: one capture per second.
					local now = os.time()
					local dir = C.ScreenshotDir()
					if now == C.lastShotSecond or fileExists(dir .. "/" .. C.ScreenshotName(now)) then
						return false
					end
					job.scale = GetScreenScale()
					job.shotAt, job.shotClock = now, seconds()
					job.existing = { }
					for time = now, now + C.FILE_WAIT_S + 1 do
						job.existing[time] = fileExists(dir .. "/" .. C.ScreenshotName(time))
					end
					C.lastShotSecond = now
					-- Taken at the end of this frame, after it is drawn.
					ConExecute("screenshot png")
					job.phase = "await"
					return false
				end
				-- The frame after the shot starts with the state the shot's frame was drawn with (the
				-- scroll limits, the Calcs layout and the hovered line are all set while drawing), so
				-- the boxes are measured now, before anything handles this frame's input.
				if not job.checkedShot then
					job.checkedShot = true
					job.shotRefusal = C.Refusal(build, job.needCalcs, true)
					if GetScreenScale() ~= job.scale then
						job.shotRefusal = "The UI scale changed during the capture; try again."
					end
					job.found, job.notShown = C.Visible(build, C.Layout(build, job.targets))
					job.screenW, job.screenH = GetScreenSize()
				end
				local dir = C.ScreenshotDir()
				local path
				for time = job.shotAt, job.shotAt + C.FILE_WAIT_S + 1 do
					local candidate = dir .. "/" .. C.ScreenshotName(time)
					if not job.existing[time] and fileExists(candidate) then
						path = candidate
						break
					end
				end
				if not path then
					if seconds() - job.shotClock > C.FILE_WAIT_S then
						return finish(nil, "Path of Building did not write the screenshot (" .. dir .. "); try again.")
					end
					return false
				end
				if job.shotRefusal then
					os.remove(path)
					return finish(nil, job.shotRefusal)
				end
				local width, height = C.PngSize(path)
				if width ~= job.screenW or height ~= job.screenH then
					os.remove(path)
					return finish(nil, "The window changed size during the capture; try again.")
				end
				local values = { }
				for _, entry in ipairs(job.found) do
					t_insert(values, {
						panel = entry.panel,
						label = entry.label,
						value = entry.value,
						box_px = T.Array(C.ToPixels(entry.rect, job.scale, width, height)),
					})
				end
				return finish({
					png = path,
					size = T.Array({ width, height }),
					scale = job.scale,
					values = T.Array(values),
					not_shown = T.Array(job.notShown),
				})
			end
			T.EachFrame(function()
				local ok, done = pcall(step)
				if not ok then
					return finish(nil, "Path of Building raised an error during the capture: "
						.. (type(done) == "table" and done.mcpFailure or tostring(done)))
				end
				return done
			end)
		end, C.TIMEOUT_S + 15)
	end,
}
