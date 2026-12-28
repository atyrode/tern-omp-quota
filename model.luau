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
}

export type Window = {
	limitId: string?,
	-- "5h", "7d", "30d"; a tier's own window carries its name ("Fable").
	name: string,
	-- Limits one model family only; the account still works for the others.
	tiered: boolean,
	used: number?,
	resetsAt: number?,
	spanMs: number?,
	-- The share of the window already behind us, 0 to 1.
	elapsed: number?,
	-- An estimate of when it runs dry at the pace so far, only when that comes
	-- before its reset.
	runsOutAt: number?,
	level: Level,
}

-- ready: has room. running: runs dry before its reset. low: nearly spent.
-- spent: nothing left until `backAt`. unknown: OMP has no reading.
export type State = "ready" | "running" | "low" | "spent" | "unknown"

export type Account = {
	id: string,
	key: string?,
	provider: string,
	name: string,
	email: string?,
	windows: { Window },
	-- The untiered window that stops the account first.
	binding: Window?,
	state: State,
	backAt: number?,
	measuredAt: number?,
	-- How many resets are saved; `savedResets` holds those OMP describes.
	resets: number,
	savedResets: { SavedReset },
	-- A usable saved reset that clears the binding window, soonest to expire.
	rescue: SavedReset?,
	resetTarget: string?,
}

local HOUR = 3600000
local DAY = 24 * HOUR
-- As Tern's own usage card: a monthly window's start is nominal, so its pace
-- comes from recorded readings, and a window that has barely begun has none.
local LONGEST_PACED = 28 * DAY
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

-- The share of a limit spent between readings: every rise, as a fall is a reset.
function model.spent(readings: { { at: number, used: number } }, from: number, to: number): number
	local total = 0
	for index = 2, #readings do
		local reading = readings[index]
		if reading.at > from and reading.at <= to then
			total += math.max(0, reading.used - readings[index - 1].used)
		end
	end
	return total
end

-- When a window is spent at the rate of the recorded week, nil without a day
-- of readings or any real spending.
local function paceFromHistory(used: number, readings: { { at: number, used: number } }?, measured: number): number?
	if not readings or #readings < 2 then
		return nil
	end
	local covered = measured - readings[1].at
	local spent = model.spent(readings, 0, measured)
	if covered < DAY or spent < 0.02 then
		return nil
	end
	return measured + covered * (1 - used) / spent
end

local function readWindow(row: any, now: number, readings: { { at: number, used: number } }?): Window
	local used: number? = row.used
	local resetsAt: number?, spanMs: number? = row.resetsAt, row.spanMs
	local measured = row.measuredAt or now
	local spent = used ~= nil and (used >= 1 or row.status == "exhausted")
	local elapsed: number? = nil
	local runsOutAt: number? = nil
	if resetsAt and spanMs then
		elapsed = math.clamp(1 - (resetsAt - now) / spanMs, 0, 1)
		local passed = spanMs - (resetsAt - measured)
		local expected = passed / spanMs
		if used and used > 0 and not spent and spanMs < LONGEST_PACED
			and expected >= SETTLED and expected < 1 and used - expected > TOLERANCE
		then
			runsOutAt = math.max(now, measured + passed * (1 - used) / used)
		elseif used and used > 0 and not spent and spanMs >= LONGEST_PACED then
			local dry = paceFromHistory(used, readings, measured)
			runsOutAt = if dry and dry < resetsAt then math.max(now, dry) else nil
		end
	end
	return {
		limitId = row.limitId,
		name = windowName(row.label, spanMs, row.tier),
		tiered = row.tier ~= nil,
		used = used,
		resetsAt = resetsAt,
		spanMs = spanMs,
		elapsed = elapsed,
		runsOutAt = runsOutAt,
		level = if used == nil or row.status == "unknown" then "unknown"
			elseif spent then "error"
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

local function judge(account: Account)
	local binding: Window? = nil
	for _, window in account.windows do
		if not window.tiered and window.level ~= "unknown" and (not binding or binds(window, binding)) then
			binding = window
		end
	end
	account.binding = binding
	if not binding then
		return
	end
	account.state = if binding.level == "error" then "spent"
		elseif (binding.used or 0) >= NEARLY_SPENT then "low"
		elseif binding.runsOutAt then "running"
		else "ready"
	local names: { [string]: string } = {}
	for _, window in account.windows do
		if window.limitId then
			names[window.limitId] = window.name
		end
	end
	for _, saved in account.savedResets do
		local clears = saved.clears
		if clears then
			local rescues = binding.limitId ~= nil and table.find(clears, binding.limitId) ~= nil
			for index, limitId in clears do
				clears[index] = names[limitId] or limitId
			end
			local rescue = account.rescue
			if rescues and saved.usable
				and (not rescue or (saved.expiresAt or math.huge) < (rescue.expiresAt or math.huge))
			then
				account.rescue = saved
			end
		end
	end
	account.backAt = if account.state == "spent" then binding.resetsAt else nil
end

-- `readings(row)` gives a row's recorded readings, oldest first.
function model.accounts(rows: { any }, now: number, readings: ((row: any) -> { { at: number, used: number } }?)?): { Account }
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
				state = "unknown" :: State,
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
		judge(account)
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
