--!strict
-- What each account can still do, from the rows `quota` parses: which window
-- binds first, whether it lasts until its reset, and what that means in a word.
local model = {}

export type Level = "ok" | "warn" | "error" | "unknown"

export type SavedReset = {
	id: string,
	usable: boolean,
	-- The windows it clears by name; nil when the provider does not say.
	clears: { string }?,
	expiresAt: number?,
	remaining: number,
	settling: boolean,
	-- The fullest limit it clears, which tells later whether it was used.
	watch: Window?,
}

export type Reading = { at: number, used: number, resetsAt: number? }

export type Window = {
	limitId: string?,
	-- "5h", "7d", "30d"; a tier's own window carries its name ("Fable").
	name: string,
	-- Limits one model family or extra usage only; the account still works.
	tiered: boolean,
	-- The model family, when it limits one.
	tier: string?,
	-- What OMP recorded of this limit, oldest first.
	readings: { Reading }?,
	used: number?,
	resetsAt: number?,
	spanMs: number?,
	-- The share of the time between its last reset and its next, 0 to 1.
	elapsed: number?,
	-- An estimate of when it runs dry at the pace so far, only when that comes
	-- before its reset.
	runsOutAt: number?,
	level: Level,
}

-- ready: has room. running: runs dry before its reset. low: nearly spent.
-- spent: nothing left until `backAt`. blocked: its organisation refuses it.
-- unknown: OMP has no reading.
export type State = "ready" | "running" | "low" | "spent" | "blocked" | "unknown"

export type Account = {
	id: string,
	key: string?,
	provider: string,
	name: string,
	email: string?,
	windows: { Window },
	-- The window that stops the account first; a tiered one only without any other.
	binding: Window?,
	state: State,
	backAt: number?,
	measuredAt: number?,
	-- How many resets are saved; `savedResets` holds those OMP describes.
	resets: number,
	savedResets: { SavedReset },
	-- A usable saved reset that lets the account go on, soonest to expire.
	rescue: SavedReset?,
	resetTarget: string?,
}

local HOUR = 3600000
local DAY = 24 * HOUR
-- As Tern's own usage card: a monthly window's start is nominal, so its pace
-- comes from recorded readings, and a window that has barely begun has none.
local LONGEST_PACED = 28 * DAY
-- A limit only ever rises until it resets; less than this is a correction, as
-- readings are whole percents.
local ROUNDING = 0.02
local SETTLED = 0.05
local TOLERANCE = 0.05
local NEARLY_SPENT = 0.9

local function windowName(label: string, spanMs: number?, tier: string?): string
	if tier then
		return string.upper(string.sub(tier, 1, 1)) .. string.sub(tier, 2)
	elseif spanMs and spanMs % DAY == 0 then
		return string.format("%dd", spanMs / DAY)
	elseif spanMs and spanMs % HOUR == 0 then
		return string.format("%dh", spanMs / HOUR)
	end
	return label
end

local function resetBetween(earlier: Reading, later: Reading): boolean
	return later.used < earlier.used - ROUNDING or (earlier.resetsAt ~= nil and later.at > earlier.resetsAt)
end

-- The share of a limit spent between two times: every rise, and all of what a
-- reading shows after a reset.
function model.spent(readings: { Reading }, from: number, to: number): number
	local total = 0
	for index = 2, #readings do
		local reading, previous = readings[index], readings[index - 1]
		if reading.at > from and reading.at <= to then
			total += if resetBetween(previous, reading) then reading.used
				else math.max(0, reading.used - previous.used)
		end
	end
	return total
end

-- When the readings show a reset after `from`, the last time known to be before it.
local function lastReset(readings: { Reading }, from: number, to: number): number?
	for index = #readings, 2, -1 do
		local reading = readings[index]
		if reading.at <= to and reading.at > from and resetBetween(readings[index - 1], reading) then
			return math.max(from, readings[index - 1].at)
		end
	end
	return nil
end

-- When a monthly window is spent at the rate recorded since its last reset, nil
-- without a day of readings or any real spending.
local function monthlyPace(used: number, readings: { Reading }?, measured: number): number?
	if not readings or #readings == 0 then
		return nil
	end
	local reset = lastReset(readings, 0, measured)
	local since = reset or readings[1].at
	local before = if reset then 0 else readings[1].used
	local covered, spent = measured - since, used - before
	if covered < DAY or spent < 0.02 then
		return nil
	end
	return measured + covered * (1 - used) / spent
end

local function readWindow(row: any, now: number, readings: { Reading }?): Window
	local used: number? = row.used
	local resetsAt: number?, spanMs: number? = row.resetsAt, row.spanMs
	local measured = math.min(row.measuredAt or now, now)
	-- OMP can report a full limit whose requests still pass; its word decides.
	local spent = row.status == "exhausted" or (row.status == nil and used ~= nil and used >= 1)
	if spent and used == nil then
		used = 1
	end
	-- It has reset since it was read, so the reading says nothing any more.
	if resetsAt and measured < resetsAt and resetsAt <= now then
		used, spent = nil, false
	end
	local elapsed: number? = nil
	local runsOutAt: number? = nil
	if resetsAt and spanMs then
		local began = resetsAt - spanMs
		-- A reset in the middle of the window starts the pace again.
		began = readings and lastReset(readings, began, measured) or began
		elapsed = math.clamp((now - began) / (resetsAt - began), 0, 1)
		if used and used > 0 and used < 1 and not spent and measured < resetsAt then
			local dry: number? = nil
			if spanMs >= LONGEST_PACED then
				dry = monthlyPace(used, readings, measured)
			else
				local passed = measured - began
				local expected = passed / (resetsAt - began)
				if passed >= SETTLED * spanMs and expected < 1
					and used - expected > (if used >= NEARLY_SPENT then 0 else TOLERANCE)
				then
					dry = measured + passed * (1 - used) / used
				end
			end
			runsOutAt = if dry and dry < resetsAt then math.max(now, dry) else nil
		end
	end
	return {
		limitId = row.limitId,
		name = windowName(row.label, spanMs, row.tier),
		tiered = row.tier ~= nil or not row.shared,
		tier = row.tier,
		readings = readings,
		used = used,
		resetsAt = resetsAt,
		spanMs = spanMs,
		elapsed = elapsed,
		runsOutAt = runsOutAt,
		level = if spent then "error"
			elseif used == nil or row.status == "unknown" then "unknown"
			elseif used >= NEARLY_SPENT or row.status == "warning" or runsOutAt then "warn"
			else "ok",
	}
end

-- Which of two windows stops the account first: a spent one that comes back
-- last, else the one that runs dry first, else the fuller one.
local function binds(a: Window, b: Window): boolean
	if (a.level == "error") ~= (b.level == "error") then
		return a.level == "error"
	elseif a.level == "error" then
		return (a.resetsAt or math.huge) > (b.resetsAt or math.huge)
	elseif a.runsOutAt ~= b.runsOutAt then
		return (a.runsOutAt or math.huge) < (b.runsOutAt or math.huge)
	end
	return (a.used or -1) > (b.used or -1)
end

local function judge(account: Account, now: number)
	local shared = false
	for _, window in account.windows do
		shared = shared or not window.tiered
	end
	local binding: Window? = nil
	local spent: { string } = {}
	for _, window in account.windows do
		if (shared and window.tiered) or window.level == "unknown" then
			continue
		end
		if window.level == "error" then
			table.insert(spent, window.limitId or "")
		end
		if not binding or binds(window, binding) then
			binding = window
		end
	end
	account.binding = binding
	local names: { [string]: string } = {}
	for _, window in account.windows do
		if window.limitId then
			names[window.limitId] = window.name
		end
	end
	if account.state == "blocked" or not binding then
		binding = nil
	else
		account.state = if binding.level == "error" then "spent"
			elseif (binding.used or 0) >= NEARLY_SPENT then "low"
			elseif binding.runsOutAt then "running"
			else "ready"
		account.backAt = if account.state == "spent" then binding.resetsAt else nil
	end

	for _, saved in account.savedResets do
		local clears = saved.clears
		for _, window in account.windows do
			local watch = saved.watch
			if window.used and window.limitId and (not clears or table.find(clears, window.limitId))
				and (not watch or window.used > (watch.used or 0))
			then
				saved.watch = window
			end
		end
		if not clears then
			continue
		end
		-- One spent window left behind keeps the account stopped.
		local helps = binding ~= nil and saved.usable and not saved.settling and account.resetTarget ~= nil
			and (saved.expiresAt == nil or saved.expiresAt > now)
		for _, limitId in if #spent > 0 then spent else { if binding then binding.limitId or "" else "" } do
			helps = helps and table.find(clears, limitId) ~= nil
		end
		for index, limitId in clears do
			clears[index] = names[limitId] or limitId
		end
		local rescue = account.rescue
		if helps and (not rescue or (saved.expiresAt or math.huge) < (rescue.expiresAt or math.huge)) then
			account.rescue = saved
		end
	end
end

-- `readings(row)` gives a row's recorded readings, oldest first.
function model.accounts(rows: { any }, now: number, readings: ((row: any) -> { Reading }?)?): { Account }
	local accounts: { Account } = {}
	local byId: { [string]: Account } = {}
	for _, row in rows do
		local id = row.provider .. ":" .. row.account
		local account = byId[id]
		if not account then
			local email: string? = row.accountEmail
			account = {
				id = id,
				key = row.accountKey,
				provider = row.provider,
				name = if email then string.match(email, "^[^@]+") or email else "Account " .. row.account,
				email = email,
				windows = {},
				binding = nil,
				state = (if row.blocked then "blocked" else "unknown") :: State,
				backAt = nil,
				measuredAt = row.measuredAt,
				resets = row.credits or 0,
				savedResets = {},
				rescue = nil,
				resetTarget = row.resetTarget,
			}
			for _, saved in row.savedResets or {} do
				table.insert(account.savedResets, {
					id = saved.id,
					usable = saved.usable,
					clears = if saved.clears then table.clone(saved.clears) else nil,
					expiresAt = saved.expiresAt,
					remaining = saved.remaining or 1,
					settling = saved.settling == true,
				})
			end
			byId[id] = account
			table.insert(accounts, account)
		end
		if row.label ~= "" then
			table.insert(account.windows, readWindow(row, now, if readings then readings(row) else nil))
		end
	end
	for _, account in accounts do
		judge(account, now)
	end
	return accounts
end

-- "3d18h", "8h16m", "12m", "<1m": a span, coarse when long.
function model.span(ms: number): string
	local minutes = math.floor(ms / 60000)
	if minutes < 1 then
		return "<1m"
	elseif minutes < 60 then
		return string.format("%dm", minutes)
	elseif minutes < 1440 then
		local rest = minutes % 60
		return string.format("%dh", minutes // 60) .. (if rest == 0 then "" else string.format("%02dm", rest))
	end
	local hours = (minutes // 60) % 24
	return string.format("%dd", minutes // 1440) .. (if hours == 0 then "" else string.format("%dh", hours))
end

-- "about 2h", "about 40m": a span that is only an estimate, no finer than it is known.
function model.estimate(ms: number): string
	local minutes = ms / 60000
	if minutes < 10 then
		return "minutes"
	elseif minutes < 55 then
		return string.format("about %dm", math.round(minutes / 10) * 10)
	elseif minutes < 47.5 * 60 then
		return string.format("about %dh", math.round(minutes / 60))
	end
	return string.format("about %dd", math.round(minutes / 1440))
end

-- Never says 0% of something used or 100% of something left to use.
function model.percent(used: number): string
	return string.format("%d%%", if used <= 0 then 0 elseif used >= 1 then 100 else math.clamp(math.round(used * 100), 1, 99))
end

return model
