--!strict
local quota = require('./quota')
local widget = require('./widget')

local REFRESH_MS = 120000
local HISTORY_MS = 900000
-- Countdowns and the reading's age move between readings.
local TICK_MS = 60000

-- Only the latest reading asked for counts and schedules the next one.
local latest = 0

local function refresh()
	latest += 1
	local mine = latest
	quota.fetch(function(rows, reason, signedOut)
		if mine ~= latest then
			return
		end
		-- The next reading is set first: nothing below may stop them.
		tern.timer(REFRESH_MS, function()
			if mine == latest then
				refresh()
			end
		end)
		widget.update(rows, reason, signedOut)
		tern.chrome.refresh()
	end)
end

local function refreshHistory()
	quota.fetchHistory(function(history)
		tern.timer(HISTORY_MS, refreshHistory)
		widget.history(history)
		tern.chrome.refresh()
	end)
end

local function tick()
	tern.timer(TICK_MS, tick)
	widget.rebuild()
	tern.chrome.refresh()
end

widget.register(refresh)
tern.timer(0, refresh)
tern.timer(0, refreshHistory)
tern.timer(TICK_MS, tick)
