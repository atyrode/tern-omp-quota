--!strict
local chat = require('./chat')
local quota = require('./quota')
local widget = require('./widget')

local REFRESH_MS = 120000
-- Countdowns and the reading's age move between readings.
local TICK_MS = 60000
-- A chat can change its account; its note is read this often.
local NOTE_MS = 3000
-- How many of those pass before Tern is asked for the pane on screen again, for
-- windows that do not tell when it changes.
local NOTES_PER_LOOK = 5
-- Tern hears of the new pane a moment after the window does.
local FOCUS_MS = 100

-- Only the latest reading asked for counts and schedules the next one.
local latest = 0

local function refresh()
	latest += 1
	local mine = latest
	quota.fetch(function(rows, reason)
		if mine ~= latest then
			return
		end
		-- The next reading is set first: nothing below may stop them.
		tern.timer(REFRESH_MS, function()
			if mine == latest then
				refresh()
			end
		end)
		widget.update(rows, reason)
		tern.chrome.refresh()
	end)
end

local function tick()
	tern.timer(TICK_MS, tick)
	widget.rebuild()
	tern.chrome.refresh()
end

local function follow(login: chat.Login?)
	widget.follow(login)
	tern.chrome.refresh()
end

local function look()
	chat.look(follow)
end

local notes = 0
local function readNotes()
	tern.timer(NOTE_MS, readNotes)
	notes += 1
	if notes % NOTES_PER_LOOK == 0 then
		look()
	else
		chat.reread(follow)
	end
end

tern.on("message", function(event)
	if type(event.data) ~= "table" or event.data.op ~= "focus" then
		return nil
	end
	local news = chat.attend(event.client, event.data.here == true)
	if news or event.data.moved then
		tern.timer(FOCUS_MS, look)
	end
	return true
end)

widget.register(refresh)
tern.timer(0, refresh)
tern.timer(TICK_MS, tick)
tern.timer(0, look)
tern.timer(NOTE_MS, readNotes)
