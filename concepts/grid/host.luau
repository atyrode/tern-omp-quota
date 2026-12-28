--!strict
local quota = require('./quota')
local widget = require('./widget')

local REFRESH_MS = 120000
-- Countdowns and the reading's age move between fetches.
local TICK_MS = 30000

local function refresh()
	quota.fetch(function(rows, reason, signedOut)
		widget.update(rows, reason, signedOut)
		tern.chrome.refresh()
		tern.timer(REFRESH_MS, refresh)
	end)
end

local function tick()
	widget.rebuild()
	tern.chrome.refresh()
	tern.timer(TICK_MS, tick)
end

widget.register()
tern.timer(0, refresh)
tern.timer(TICK_MS, tick)
