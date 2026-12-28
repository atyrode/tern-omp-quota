--!strict
-- What each account can still do, from the rows `quota` parses: which window
-- binds first, whether it lasts until its reset, and what that means in a word.
local model = {}

export type Level = "ok" | "warn" | "error" | "unknown"

export type Window = {
	-- "5h", "7d", "30d"; a tier's own window carries its name ("Fable").
	name: string,
	-- Limits one model family only; the account still works for the others.
	tiered: boolean,
	used: number?,
	resetsAt: number?,
	spanMs: number?,
	-- The share of the window already behind us, 0 to 1.
	elapsed: number?,
	-- When it runs dry at the pace so far, only when that comes before its reset.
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
	resets: number,
	usableResets: number?,
	resetExpiries: { number },
}

local HOUR = 3600000
local DAY = 24 * HOUR
-- As Tern's own usage card: a monthly window's start is nominal, so it has no
-- pace, and neither does a window that has barely begun.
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

local function readWindow(row: any, now: number): Window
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
		end
	end
	return {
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
	account.backAt = if account.state == "spent" then binding.resetsAt else nil
end

function model.accounts(rows: { any }, now: number): { Account }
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
				usableResets = row.redeemable,
				resetExpiries = row.creditExpiries or {},
			}
			byId[id] = account
			table.insert(accounts, account)
		end
		if row.label ~= "" then
			table.insert(account.windows, readWindow(row, now))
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

-- Never says 0% of something used or 100% of something left to use.
function model.percent(used: number): string
	return string.format("%d%%", if used <= 0 then 0 elseif used >= 1 then 100 else math.clamp(math.round(used * 100), 1, 99))
end

return model
