--!strict
local quota = require('./quota')
local widget = require('./widget')

local REFRESH_MS = 120000

local function refresh()
	quota.fetch(function(rows)
		widget.update(rows)
		tern.chrome.refresh()
		tern.timer(REFRESH_MS, refresh)
	end)
end

widget.register()
tern.timer(0, refresh)
