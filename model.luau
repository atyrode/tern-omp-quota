--!strict
-- How much of each account's quota is used, from the rows `quota` parses: its
-- longest window, the short one beside it, and what both mean in a word. Only
-- what OMP reports, no forecast.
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

export type Window = {
	limitId: string?,
	-- "5h", "7d", "30d", "1mo"; a tier's own window carries its name ("Fable").
	name: string,
	-- Limits one model family or extra usage only; the account still works.
	tiered: boolean,
	-- The model family, when it limits one.
	tier: string?,
	used: number?,
	resetsAt: number?,
	spanMs: number?,
	level: Level,
}

-- available: under 90% used. low: nearly used up. spent: nothing left until
-- `backAt`. blocked: its organisation refuses it. unknown: there is no reading.
export type State = "available" | "low" | "spent" | "blocked" | "unknown"

export type Account = {
	id: string,
	key: string?,
	provider: string,
	name: string,
	email: string?,
	-- What its limits are of, when that says more than its address.
	detail: string?,
	windows: { Window },
	-- The longest window (7d, 30d, 1mo), which the account is read by; a tiered one
	-- only without any other.
	main: Window?,
	-- The short window beside it (5h).
	short: Window?,
	-- The one of the two that sets the state.
	binding: Window?,
	-- The share of the main limit about to be lost: it resets soon and much of it
	-- is unused.
	unused: number?,
	state: State,
	backAt: number?,
	measuredAt: number?,
	-- How many resets are saved; `savedResets` holds those OMP describes.
	resets: number,
	savedResets: { SavedReset },
	resetTarget: string?,
	logins: { number },
	-- Whether OMP keeps it for last; nil when that cannot be switched.
	paused: boolean?,
}

local HOUR = 3600000
local DAY = 24 * HOUR
local NEARLY_SPENT = 0.9
-- "Soon" is the last part of a window, about a day of a week; "much" is twice
-- what an even pace would have left by then.
local SOON = 0.15
local MUCH = 0.3

local function windowName(label: string, spanMs: number?, tier: string?, monthly: boolean?): string
	if tier then
		return string.upper(string.sub(tier, 1, 1)) .. string.sub(tier, 2)
	elseif monthly then
		return "1mo"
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
	return {
		limitId = row.limitId,
		name = windowName(row.label, spanMs, row.tier, row.monthly),
		tiered = row.tier ~= nil or not row.shared,
		tier = row.tier,
		used = used,
		resetsAt = resetsAt,
		spanMs = spanMs,
		level = if spent then "error"
			elseif used == nil or row.status == "unknown" then "unknown"
			elseif used >= NEARLY_SPENT or row.status == "warning" then "warn"
			else "ok",
	}
end

-- Which of two windows sets the state: a spent one that comes back last, else the
-- fuller one.
local function binds(a: Window, b: Window): boolean
	if (a.level == "error") ~= (b.level == "error") then
		return a.level == "error"
	elseif a.level == "error" then
		return (a.resetsAt or math.huge) > (b.resetsAt or math.huge)
	end
	return (a.used or -1) > (b.used or -1)
end

local function judge(account: Account, now: number)
	local shared = false
	local names: { [string]: string } = {}
	for _, window in account.windows do
		shared = shared or not window.tiered
		if window.limitId then
			names[window.limitId] = window.name
		end
	end
	local binding: Window?, main: Window?, short: Window? = nil, nil, nil
	for _, window in account.windows do
		if window.level == "unknown" or (shared and window.tiered) then
			continue
		end
		if not binding or binds(window, binding) then
			binding = window
		end
		local span = window.spanMs or 0
		if not main or span > (main.spanMs or 0) then
			main, short = window, main or short
		elseif not short or span < (short.spanMs or 0) then
			short = window
		end
	end
	account.binding, account.main, account.short = binding, main, short
	if binding and account.state ~= "blocked" then
		account.state = if binding.level == "error" then "spent" elseif binding.level == "warn" then "low" else "available"
		account.backAt = if account.state == "spent" then binding.resetsAt else nil
	end

	if account.state == "available" and main and not main.tiered and main.used and main.resetsAt and main.spanMs
		and main.spanMs >= DAY and main.resetsAt > now and main.resetsAt - now <= SOON * main.spanMs
		and 1 - main.used >= MUCH
	then
		account.unused = 1 - main.used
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
		for index, limitId in clears or {} do
			(clears :: { string })[index] = names[limitId] or limitId
		end
	end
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
				name = if email then string.match(email, "^[^@]+") or email
					else row.accountName or "Account " .. row.account,
				email = email,
				detail = row.detail,
				windows = {},
				main = nil,
				short = nil,
				binding = nil,
				unused = nil,
				state = (if row.blocked then "blocked" else "unknown") :: State,
				backAt = nil,
				measuredAt = row.measuredAt,
				resets = row.credits or 0,
				savedResets = {},
				resetTarget = row.resetTarget,
				logins = row.logins or {},
				paused = row.paused,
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
			table.insert(account.windows, readWindow(row, now))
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

-- Never says 0% of something used or 100% of something left to use.
function model.percent(used: number): string
	return string.format("%d%%", if used <= 0 then 0 elseif used >= 1 then 100 else math.clamp(math.round(used * 100), 1, 99))
end

return model
