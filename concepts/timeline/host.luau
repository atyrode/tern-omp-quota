--!strict
local quota = require('./quota')
local widget = require('./widget')

local REFRESH_MS = 120000
local HISTORY_MS = 900000
local HISTORY_ARGS = { "usage", "--history", "--days", "7", "--json", "--no-extensions" }

local historyStarted: number? = nil

local function runOmp(callback: (ProcessResult?) -> ())
	local options = { timeout_ms = 30000 }
	local function start(executable: string): boolean
		return (pcall(tern.process.run, { executable, table.unpack(HISTORY_ARGS) }, options, callback))
	end
	-- The same two places `quota` looks for OMP.
	local user = tern.getenv("USER") or tern.getenv("LOGNAME")
	if start("omp") or (user and start("/etc/profiles/per-user/" .. user .. "/bin/omp")) then
		return
	end
	tern.timer(0, function()
		callback(nil)
	end)
end

local function refreshHistory()
	local now = os.time() * 1000
	if historyStarted and now - historyStarted < HISTORY_MS then
		return
	end
	historyStarted = now
	runOmp(function(result)
		local entries: any = nil
		if result and not result.timed_out and result.status == 0 then
			local ok, payload = pcall(tern.json.decode, result.stdout)
			if ok and type(payload) == "table" and type(payload.entries) == "table" then
				entries = payload.entries
			end
		end
		widget.history(entries)
		tern.chrome.refresh()
	end)
end

local function refresh()
	refreshHistory()
	quota.fetch(function(rows, reason, signedOut)
		widget.update(rows, reason, signedOut)
		tern.chrome.refresh()
		tern.timer(REFRESH_MS, refresh)
	end)
end

widget.register()
tern.timer(0, refresh)
