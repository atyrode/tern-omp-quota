local quota = {}

local ATTEMPTS_KEY = "resetAttempts"
local ATTEMPT_KEPT_MS = 86400000
local SPEND_TIMEOUT_MS = 90000
-- A provider can still apply a reset this long after omp gave up on it.
local LATE_MS = 60000

-- A banked reset: which limits it clears (nil when the provider does not say).
type SavedReset = {
	id: string,
	usable: boolean,
	clears: { string }?,
	expiresAt: number?,
	-- How many times it can still be used.
	remaining: number,
	-- Spending it was tried and no later reading says yet whether it went.
	settling: boolean,
}

-- What a later reading is compared with to tell whether a reset went: how many
-- were left, and the fullest limit it clears.
export type Before = { remaining: number, limitId: string?, used: number?, resetsAt: number? }

-- An attempt to spend a reset. It is over at `settlesAt`; OMP confirmed it when
-- `sure`.
type Attempt = Before & { target: string, credit: string, settlesAt: number, sure: boolean }

-- spent: it is gone. refused: it is still there. unknown: it may be gone, so it
-- is not offered again before a later reading tells.
export type Outcome = "spent" | "refused" | "unknown"

type Row = {
	provider: string,
	account: number,
	accountKey: string?,
	accountEmail: string?,
	-- What to call an account its tool does not name, and what its limits are of.
	accountName: string?,
	detail: string?,
	label: string,
	used: number?,
	resetsAt: number?,
	credits: number?,
	savedResets: { SavedReset }?,
	-- What `omp usage reset` takes to spend one of this account's resets.
	resetTarget: string?,
	-- The numbers OMP gives this account's logins.
	logins: { number }?,
	status: string?,
	limitId: string?,
	-- Whether it stops everything the account does, not one model or extra usage.
	shared: boolean,
	-- The organisation's policy refuses this account, whatever its quota.
	blocked: boolean,
	tier: string?,
	spanMs: number?,
	-- A calendar month, whatever its length.
	monthly: boolean?,
	measuredAt: number?,
	-- The fields OMP's routing rules name this account by.
	identity: any?,
	-- Whether such a rule keeps it for last; nil when that cannot be switched.
	paused: boolean?,
}

type Callback = (rows: { Row }?, reason: string?) -> ()

export type Change = { provider: string, identity: any, paused: boolean }

type Account = {
	provider: string,
	email: string?,
	emailKey: string?,
	orgId: string?,
	stableKey: string?,
	status: string?,
	report: any,
}

local function identifier(value: unknown): string?
	if type(value) == "string" and #value <= 1024 and string.match(value, "^[^%s%c]+$") then
		return value
	end
	return nil
end

local function emailIdentity(value: unknown): string?
	if type(value) ~= "string" or #value > 254 then
		return nil
	end
	local address, domain = string.match(value, "^ *([%w.!#$%%&'*+/=?^_`{|}~%-]+)@([%w.%-]+) *$")
	if not address or not domain or #address > 64 or string.sub(address, 1, 1) == "."
		or string.sub(address, -1) == "." or string.find(value, "..", 1, true)
		or not string.find(domain, ".", 1, true)
		or string.sub(domain, 1, 1) == "." or string.sub(domain, -1) == "."
	then
		return nil
	end
	for label in string.gmatch(domain, "[^.]+") do
		if #label > 63 or string.sub(label, 1, 1) == "-" or string.sub(label, -1) == "-" then
			return nil
		end
	end
	return string.lower(address .. "@" .. domain)
end

local function addIdentity(counts: { [string]: number }, key: string?)
	if key then
		counts[key] = (counts[key] or 0) + 1
	end
end

local function isDisabled(entry: any): boolean
	return type(entry) == "table"
		and (entry.disabled == true or entry.enabled == false or entry.status == "disabled"
			or type(entry.disabledAtMs) == "number")
end

local REPORTED: { [string]: boolean } = { anthropic = true, ["openai-codex"] = true, ["google-ai-ultra"] = true }

-- How long the calendar month that ends at `endsAt` is: from the same day of the
-- month before, or that month's last day. Nil when it is no date.
local function monthSpan(endsAt: number): number?
	local date = os.date("!*t", endsAt // 1000)
	if not date then
		return nil
	end
	local first = os.time({ year = date.year, month = date.month, day = 1 })
	local before = os.time({
		year = if date.month == 1 then date.year - 1 else date.year,
		month = if date.month == 1 then 12 else date.month - 1,
		day = 1,
	})
	if not first or not before then
		return nil
	end
	return math.max((first - before) * 1000, date.day * 86400000)
end

local function accountIdentity(report: any, status: string?): Account?
	if type(report) ~= "table" then
		return nil
	end
	-- Skip disabled accounts before reading identities or assigning display ordinals.
	-- A quota denial (for example, allowed=false) is not a disabled credential.
	if isDisabled(report) or isDisabled(report.metadata) then
		return nil
	end
	local provider = report.provider
	if not REPORTED[provider] then
		return nil
	end
	local identity = if status then report else report.metadata
	local email = if type(identity) == "table" then identity.email else nil
	local accountId = if type(identity) == "table" then identifier(identity.accountId) else nil
	local orgId = if type(identity) == "table" then identifier(identity.orgId) else nil
	local normalized = emailIdentity(email)
	local prefix = provider .. "\0"
	local emailKey = if normalized then prefix .. "email\0" .. normalized else nil
	local stableKey: string? = nil
	if provider == "openai-codex" then
		local workspace = accountId or orgId
		-- This ID identifies a ChatGPT workspace, not an individual seat.
		if workspace and normalized then
			stableKey = prefix .. "workspace\0" .. workspace .. "\0" .. normalized
		end
	elseif accountId then
		-- A Claude account can hold several org-scoped subscriptions.
		stableKey = prefix .. "account\0" .. accountId .. "\0" .. (orgId or "")
	end
	-- Keep candidate identities local; only the selected digest leaves the host parser.
	return {
		provider = provider,
		email = if type(email) == "string" and string.find(email, "%S") and not string.find(email, "%c")
			then email else nil,
		emailKey = emailKey,
		orgId = orgId,
		stableKey = stableKey,
		status = status,
		report = report,
	}
end

local function finiteNumber(value: unknown): number?
	if type(value) == "number" and math.abs(value) < math.huge then
		return value
	end
	return nil
end

local function parseExpiry(value: unknown): number?
	if type(value) ~= "string" then
		return nil
	end
	local year, month, day, hour, minute, second, suffix =
		string.match(value, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
	if not year then
		return nil
	end

	local milliseconds = 0
	local fraction, zone = string.match(suffix, "^%.(%d+)(.*)$")
	if fraction then
		milliseconds = tonumber(string.sub(fraction .. "000", 1, 3)) or 0
		suffix = zone
	end
	local offset = 0
	if suffix ~= "Z" then
		local sign, zoneHour, zoneMinute = string.match(suffix, "^([+-])(%d%d):(%d%d)$")
		local hours, minutes = tonumber(zoneHour), tonumber(zoneMinute)
		if not sign or not hours or not minutes or hours > 23 or minutes > 59 then
			return nil
		end
		offset = (hours * 60 + minutes) * 60 * (if sign == "+" then 1 else -1)
	end

	-- Luau interprets os.time date tables in UTC. Round-trip to reject overflowed fields.
	local seconds = os.time({
		year = tonumber(year), month = tonumber(month), day = tonumber(day),
		hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
	})
	if not seconds or os.date("!%Y-%m-%dT%H:%M:%S", seconds) ~= string.sub(value, 1, 19) then
		return nil
	end
	return (seconds - offset) * 1000 + milliseconds
end

-- What `omp usage reset` is given for one saved reset, and its attempt's mark.
local function attemptKey(target: string, creditId: string): string
	return tern.sha256(target .. ":" .. creditId)
end

-- Attempts no reading has settled. Kept on disk, so a reload in the middle of
-- one cannot offer that reset again.
local function attempts(): { [string]: Attempt }
	local ok, stored = pcall(tern.kv.get, ATTEMPTS_KEY)
	local open: { [string]: Attempt } = {}
	if ok and type(stored) == "table" then
		local oldest = os.time() * 1000 - ATTEMPT_KEPT_MS
		for key, attempt in stored do
			if type(attempt) == "table" and (finiteNumber(attempt.settlesAt) or 0) > oldest then
				open[key] = attempt
			end
		end
	end
	return open
end

local function keep(open: { [string]: Attempt }): boolean
	return (pcall(tern.kv.set, ATTEMPTS_KEY, open))
end

-- What later readings said of attempts, for the card to tell.
local verdicts: { [string]: Outcome } = {}

-- Compares an account's reading with the attempts on it. `saved` is nil when
-- the reading has no list of resets.
local function settle(target: string, measuredAt: number, saved: { SavedReset }?, limits: { [string]: number })
	local open = attempts()
	local changed = false
	for key, attempt in open do
		if attempt.target ~= target then
			continue
		end
		local listed: SavedReset? = nil
		for _, reset in saved or {} do
			if reset.id == attempt.credit then
				listed = reset
			end
		end
		local verdict: Outcome = "unknown"
		if measuredAt > attempt.settlesAt then
			local used = if attempt.limitId then limits[attempt.limitId] else nil
			-- OMP can repeat an old list of resets in a new reading, but not an old
			-- limit. Once that limit has reset by itself, only the list is left.
			local comparable = used ~= nil and attempt.used ~= nil and measuredAt < (attempt.resetsAt or math.huge)
			local fell = comparable and (used :: number) < (attempt.used :: number) - 0.02
			if fell or attempt.sure then
				verdict = "spent"
			elseif saved and listed and listed.remaining >= attempt.remaining then
				verdict = "refused"
			end
			if saved and (not listed or listed.remaining < attempt.remaining) then
				verdict = "spent"
				open[key] = nil
				changed = true
			elseif verdict == "refused" then
				open[key] = nil
				changed = true
			end
		end
		if verdict ~= "unknown" then
			verdicts[key] = verdict
		end
		if listed then
			listed.settling = open[key] ~= nil
		end
	end
	if changed then
		keep(open)
	end
end

function quota.verdict(target: string, creditId: string): Outcome
	return verdicts[attemptKey(target, creditId)] or "unknown"
end

local function savedResets(provider: string, details: unknown): { SavedReset }
	local saved: { SavedReset } = {}
	if type(details) ~= "table" then
		return saved
	end
	for _, detail in ipairs(details :: { any }) do
		local id = if type(detail) == "table" then detail.id else nil
		-- The id becomes part of a command argument.
		if type(id) ~= "string" or not string.match(id, "^[%w][%w_.%-]*$") or #id > 128 then
			continue
		end
		local remaining = finiteNumber(detail.remainingCount)
		if (remaining and remaining < 1) or detail.status == "redeemed" or detail.status == "expired" then
			continue
		end
		local clears: { string }? = nil
		if type(detail.clears) == "table" then
			clears = {}
			for _, limitId in ipairs(detail.clears) do
				if type(limitId) == "string" then
					table.insert(clears :: { string }, limitId)
				end
			end
		end
		table.insert(saved, {
			id = id,
			usable = if type(detail.usable) == "boolean" then detail.usable
				else provider == "openai-codex" and (detail.status == nil or detail.status == "available"),
			clears = clears,
			expiresAt = parseExpiry(detail.expiresAt),
			remaining = remaining or 1,
			settling = false,
		})
	end
	return saved
end

local function policyKey(provider: string, identity: any): string
	return table.concat({ provider, tostring(identity.accountId), string.lower(tostring(identity.email)), tostring(identity.orgId) }, "\0")
end

local function parseUsage(stdout: string): ({ Row }?, string?)
	if not string.find(stdout, "%S") then
		return nil, "OMP returned no usage data."
	end

	local decoded, payload = pcall(tern.json.decode, stdout)
	if not decoded then
		return nil, "OMP returned invalid usage JSON."
	end
	if type(payload) ~= "table" or type(payload.reports) ~= "table" then
		return nil, "OMP returned an unexpected usage report."
	end

	local accounts: { Account } = {}
	local emailCounts: { [string]: number } = {}
	local stableCounts: { [string]: number } = {}
	local function collect(reports: any, status: string?)
		if type(reports) ~= "table" then
			return
		end
		for _, report in ipairs(reports) do
			local account = accountIdentity(report, status)
			if account then
				addIdentity(emailCounts, account.emailKey)
				addIdentity(stableCounts, account.stableKey)
				table.insert(accounts, account)
			end
		end
	end
	collect(payload.reports, nil)
	collect(payload.accountsWithoutUsage, "unknown")

	local rejected: { [string]: boolean } = {}
	if type(payload.orgPolicyRejectedAccounts) == "table" then
		for _, account in ipairs(payload.orgPolicyRejectedAccounts) do
			if type(account) == "table" and type(account.provider) == "string" then
				rejected[policyKey(account.provider, account)] = true
			end
		end
	end

	local rows: { Row } = {}
	local ordinals: { [string]: number } = {}
	for _, entry in ipairs(accounts) do
		local provider = entry.provider
		-- Ordinals are display-only. Refuse ambiguous keys even when one report has no windows.
		local account = (ordinals[provider] or 0) + 1
		ordinals[provider] = account
		local accountKey: string? = nil
		local stableKey, emailKey = entry.stableKey, entry.emailKey
		if stableKey then
			if stableCounts[stableKey] == 1 then
				accountKey = tern.sha256(stableKey)
			end
		elseif emailKey and emailCounts[emailKey] == 1 then
			local orgId = entry.orgId
			accountKey = tern.sha256(if orgId then emailKey .. "\0" .. orgId else emailKey)
		end
		local report = entry.report
		local firstRow = #rows + 1
		local resetCredits = report.resetCredits
		local credits = if type(resetCredits) == "table" then finiteNumber(resetCredits.availableCount) else nil
		if credits and (credits < 0 or credits % 1 ~= 0) then
			credits = nil
		end
		local metadata = if type(report.metadata) == "table" then report.metadata else {}
		local credentialId = finiteNumber(metadata.credentialId)
		local resetTarget = if credentialId and credentialId > 0 and credentialId % 1 == 0
			then string.format("%s/%d", provider, credentialId) else nil
		-- OMP reports several logins of one account together.
		local logins: { number } = if resetTarget then { credentialId :: number } else {}
		for _, id in ipairs(if type(metadata.credentialIds) == "table" then metadata.credentialIds else {}) do
			if type(id) == "number" then
				table.insert(logins, id)
			end
		end
		local measuredAt = finiteNumber(report.fetchedAt)
		local saved = if credits then savedResets(provider, resetCredits.credits) else nil
		if resetTarget and measuredAt then
			local usedBy: { [string]: number } = {}
			for _, limit in ipairs(if type(report.limits) == "table" then report.limits else {}) do
				if type(limit) == "table" and type(limit.id) == "string" and type(limit.amount) == "table" then
					usedBy[limit.id] = finiteNumber(limit.amount.usedFraction) :: any
				end
			end
			settle(resetTarget, measuredAt, saved, usedBy)
		end
		local blocked = rejected[policyKey(provider, if entry.status then report else metadata)] == true

		if not entry.status and type(report.limits) == "table" then
			for _, limit in ipairs(report.limits) do
				if type(limit) ~= "table" or type(limit.label) ~= "string" or limit.label == "" then
					continue
				end
				local amount, window = limit.amount, limit.window
				local used = if type(amount) == "table" then finiteNumber(amount.usedFraction) else nil
				local resetsAt = if type(window) == "table" then finiteNumber(window.resetsAt) else nil
				local spanMs = if type(window) == "table" then finiteNumber(window.durationMs) else nil
				local monthly = type(window) == "table" and window.id == "monthly"
				if monthly and resetsAt and not spanMs then
					spanMs = monthSpan(resetsAt)
				end
				local tier = if type(limit.scope) == "table" then limit.scope.tier else nil
				local limitId = if type(limit.id) == "string" then limit.id else nil
				local status = limit.status
				if status ~= "ok" and status ~= "warning" and status ~= "exhausted" then
					status = if status == "unknown" or used == nil then "unknown" else nil
				end
				table.insert(rows, {
					provider = provider,
					account = account,
					accountKey = accountKey,
					accountEmail = entry.email,
					label = limit.label,
					used = if used then math.clamp(used, 0, 1) else nil,
					resetsAt = resetsAt,
					credits = credits,
					savedResets = saved,
					resetTarget = resetTarget,
					logins = logins,
					limitId = limitId,
					-- Every model of a Google plan draws on its one allowance.
					shared = provider == "google-ai-ultra" or (type(limit.scope) == "table" and limit.scope.shared == true),
					blocked = blocked,
					status = status,
					tier = if type(tier) == "string" and tier ~= "" then tier else nil,
					spanMs = if spanMs and spanMs > 0 then spanMs else nil,
					monthly = monthly,
					measuredAt = measuredAt,
					identity = if entry.status then report else metadata,
				})
			end
		end
		if #rows < firstRow then
			table.insert(rows, {
				provider = provider,
				account = account,
				accountKey = accountKey,
				accountEmail = entry.email,
				label = "",
				shared = false,
				blocked = blocked,
				credits = credits,
				savedResets = saved,
				resetTarget = resetTarget,
				logins = logins,
				status = entry.status or "unknown",
				measuredAt = measuredAt,
				identity = if entry.status then report else metadata,
			})
		end
	end

	return rows, nil
end

local function profileExecutable(program: string): string?
	local user = tern.getenv("USER") or tern.getenv("LOGNAME")
	if user and string.match(user, "^[%w_][%w_.-]*$") then
		local path = "/etc/profiles/per-user/" .. user .. "/bin/" .. program
		if tern.fs.exists(path) then
			return path
		end
	end
	return nil
end

type Exit = { status: number, stdout: string, stderr: string, timed_out: boolean }

-- Runs `program` with `args`; `done` always comes later, never from this call.
-- No exit means that it could not be started. `env` is added to the host's own.
local function run(
	program: string,
	args: { string },
	timeoutMs: number,
	done: (exit: Exit?) -> (),
	env: { [string]: string }?
)
	local argv = { program, table.unpack(args) }
	local options = { timeout_ms = timeoutMs, env = env }

	-- Spawning raises synchronously.
	if pcall(tern.process.run, argv, options, done) then
		return
	end
	local profile = profileExecutable(program)
	if profile then
		argv[1] = profile
		if pcall(tern.process.run, argv, options, done) then
			return
		end
	end
	tern.timer(0, function()
		done(nil)
	end)
end

local function failure(program: string, exit: Exit?): string?
	if not exit then
		return program .. " is not installed on this host"
	elseif exit.timed_out then
		return program .. " timed out"
	elseif exit.status ~= 0 then
		return `{program} failed (exit {exit.status})`
	end
	return nil
end

local ANTIGRAVITY_SPANS: { [string]: number } = { weekly = 7 * 86400000, ["5h"] = 5 * 3600000 }
-- How long its last good reading stands in for one that failed.
local ANTIGRAVITY_KEPT_MS = 900000
local antigravityRows: { Row } = {}
local antigravityAt = 0

-- `agy` does not say which account it reads, so the line carries its own name.
local function antigravityRow(now: number): Row
	return {
		provider = "antigravity",
		account = 1,
		accountKey = tern.sha256("antigravity"),
		accountName = "Antigravity",
		detail = "Gemini models",
		label = "",
		shared = true,
		blocked = false,
		measuredAt = now,
	}
end

-- The Gemini limits in `agy usage --json`. Its small group of other makers'
-- models is left out.
local function parseAntigravity(stdout: string, now: number): { Row }?
	local decoded, payload = pcall(tern.json.decode, stdout)
	local command = if decoded and type(payload) == "table" then payload.command else nil
	local data = if type(command) == "table" then command.data else nil
	if type(data) ~= "table" or type(data.groups) ~= "table" then
		return nil
	end
	local rows: { Row } = {}
	for _, group in ipairs(data.groups) do
		for _, bucket in ipairs(if type(group) == "table" and type(group.buckets) == "table" then group.buckets else {}) do
			if type(bucket) ~= "table" or type(bucket.id) ~= "string" or string.sub(bucket.id, 1, 7) ~= "gemini-" then
				continue
			end
			local left, resetsAt = finiteNumber(bucket.remaining_fraction), parseExpiry(bucket.reset_time)
			local spanMs = if type(bucket.window) == "string" then ANTIGRAVITY_SPANS[bucket.window] else nil
			-- A 5h window without a reset time has not started.
			if not left or not spanMs or (bucket.window == "5h" and not resetsAt) then
				continue
			end
			local row = antigravityRow(now)
			row.label = "Antigravity " .. bucket.window
			row.limitId = "antigravity:" .. bucket.id
			row.used = math.clamp(1 - left, 0, 1)
			row.resetsAt = resetsAt
			row.spanMs = spanMs
			table.insert(rows, row)
		end
	end
	return if #rows > 0 then rows else nil
end

-- With a session bus agy keeps its login in the keyring, without one in a file of
-- its own. A host that has the bus but no keyring may be signed in only there.
local NO_SESSION_BUS = { DBUS_SESSION_BUS_ADDRESS = "", XDG_RUNTIME_DIR = "/nonexistent" }

local function signedOut(exit: Exit): boolean
	return exit.status ~= 0 and string.find(string.lower(exit.stderr .. exit.stdout), "sign in", 1, true) ~= nil
end

local function readAntigravity(done: (rows: { Row }) -> ())
	-- Each call would leave a log file of its own in agy's folder. The option goes
	-- first: agy 1.6.4 no longer takes it after "usage".
	local args = { "--log-file", "/dev/null", "usage", "--json" }
	local function finish(exit: Exit?)
		if not exit then
			done({})
			return
		end
		local now = os.time() * 1000
		local rows = if exit.status == 0 and not exit.timed_out then parseAntigravity(exit.stdout, now) else nil
		if rows then
			antigravityRows, antigravityAt = rows, now
		elseif signedOut(exit) or now - antigravityAt > ANTIGRAVITY_KEPT_MS then
			local why = if signedOut(exit) then "agy is signed out on this host" else failure("agy", exit)
			local row = antigravityRow(now)
			row.status = "unknown"
			row.detail = "Gemini models · " .. (why or "agy gave no quota")
			antigravityRows, antigravityAt = { row }, 0
		end
		done(antigravityRows)
	end
	run("agy", args, 20000, function(exit)
		if exit and signedOut(exit) then
			run("agy", args, 20000, finish, NO_SESSION_BUS)
		else
			finish(exit)
		end
	end)
end

---- pausing accounts ---------------------------------------------------------

-- OMP has no switch for an account. A rule that holds back all of its quota, at
-- the lowest priority, makes OMP take the others first, also in sessions already
-- open. The reserve alone would not do: accounts nearly used up are in theirs
-- too, and a paused one could win.
local POLICIES = "auth.accountPolicies"
local PAUSED_RESERVE, PAUSED_PRIORITY = 100, -1000
-- The rules that pausing replaced, to put back.
local REPLACED_KEY = "replacedPolicies"

local function pauses(policy: any): boolean
	return policy.reservePct == PAUSED_RESERVE and policy.priority == PAUSED_PRIORITY
end

-- Whether a rule is about this account: each field it gives is the account's, to
-- the letter, as OMP compares them.
local function concerns(policy: any, provider: string, identity: any): boolean
	if type(policy) ~= "table" or policy.provider ~= provider or type(policy.account) ~= "table" then
		return false
	end
	for field, value in policy.account do
		if value ~= identity[field] then
			return false
		end
	end
	return next(policy.account) ~= nil
end

local function ruleKey(provider: string, account: any): string
	local parts = { provider }
	for _, field in { "email", "accountId", "projectId", "orgId" } do
		table.insert(parts, tostring(account[field]))
	end
	return tern.sha256(table.concat(parts, "\0"))
end

local function readPolicies(done: (policies: { any }?, reason: string?) -> ())
	run("omp", { "config", "get", POLICIES, "--json" }, 15000, function(exit)
		local reason = failure("omp", exit)
		if not exit or reason then
			done(nil, reason)
			return
		end
		local decoded, payload = pcall(tern.json.decode, exit.stdout)
		local policies = if decoded and type(payload) == "table" then payload.value else nil
		if type(policies) ~= "table" then
			done(nil, "OMP gave no account rules")
			return
		end
		done(policies, nil)
	end)
end

-- Pauses or resumes accounts. OMP refuses to start with two rules for one
-- account, so a rule that is there is changed in its place, and nothing is
-- written unless the rules could be read.
function quota.setPaused(changes: { Change }, callback: (reason: string?) -> ())
	readPolicies(function(policies, reason)
		if not policies then
			callback(reason)
			return
		end
		local readable, replaced = pcall(tern.kv.get, REPLACED_KEY)
		if not readable or type(replaced) ~= "table" then
			replaced = {}
		end
		local rules: { any } = {}
		local found: { [Change]: boolean } = {}
		for _, policy in ipairs(policies) do
			local rule: any = policy
			for _, change in changes do
				if concerns(policy, change.provider, change.identity) then
					found[change] = true
					local key = ruleKey(policy.provider, policy.account)
					if change.paused and not pauses(policy) then
						replaced[key] = policy
						rule = {
							provider = policy.provider,
							account = policy.account,
							reservePct = PAUSED_RESERVE,
							priority = PAUSED_PRIORITY,
						}
					elseif not change.paused and pauses(policy) then
						rule = replaced[key]
					end
				end
			end
			if rule then
				table.insert(rules, rule)
			end
		end
		for _, change in changes do
			if change.paused and not found[change] then
				local account = { email = change.identity.email, orgId = change.identity.orgId }
				replaced[ruleKey(change.provider, account)] = nil
				table.insert(rules, {
					provider = change.provider,
					account = account,
					reservePct = PAUSED_RESERVE,
					priority = PAUSED_PRIORITY,
				})
			end
		end
		if not pcall(tern.kv.set, REPLACED_KEY, replaced) then
			callback("could not write to disk")
			return
		end
		run("omp", { "config", "set", POLICIES, tern.json.encode(tern.json.array(rules)) }, 15000, function(exit)
			callback(failure("omp", exit))
		end)
	end)
end

-- Tells which accounts are paused. An account can be switched when OMP has
-- another one of its provider to take instead, and its address and organisation
-- name it alone. OMP stops at a rule that fits two logins, which one by address
-- alone would come to do once that address gets another login.
local function markPaused(rows: { Row }, policies: { any })
	local accounts: { [string]: number } = {}
	local logins: { [string]: number } = {}
	local shared: { [string]: boolean } = {}
	local function login(row: Row): string
		return table.concat({ row.provider, tostring(row.identity.email), tostring(row.identity.orgId) }, "\0")
	end
	for _, row in rows do
		accounts[row.provider] = math.max(accounts[row.provider] or 0, row.account)
		if row.identity then
			local key = login(row)
			shared[key] = shared[key] or (logins[key] or row.account) ~= row.account
			logins[key] = row.account
		end
	end
	for _, row in rows do
		local identity = row.identity
		if accounts[row.provider] > 1 and row.accountKey and identity and emailIdentity(identity.email)
			and identifier(identity.orgId) and not shared[login(row)]
		then
			row.paused = false
			for _, policy in ipairs(policies) do
				if concerns(policy, row.provider, identity) and pauses(policy) then
					row.paused = true
				end
			end
		end
	end
end

-- One reading of every account, once OMP and Antigravity have answered. Without
-- OMP's there is none; without Antigravity's, only its line is missing.
function quota.fetch(callback: Callback)
	local waiting = 3
	local rows: { Row }?, reason: string? = nil, nil
	local antigravity: { Row } = {}
	local policies: { any }? = nil
	local function arrived()
		waiting -= 1
		if waiting > 0 then
			return
		end
		if rows then
			if policies then
				markPaused(rows, policies)
			end
			table.move(antigravity, 1, #antigravity, #rows + 1, rows)
		end
		callback(rows, reason)
	end
	run("omp", { "usage", "--json", "--no-extensions" }, 30000, function(exit)
		reason = failure("omp", exit)
		if exit and not reason then
			rows, reason = parseUsage(exit.stdout)
		end
		arrived()
	end)
	readPolicies(function(found)
		policies = found
		arrived()
	end)
	readAntigravity(function(found)
		antigravity = found
		arrived()
	end)
end

-- Why OMP spent nothing, as far as its answer tells. It looks the account's
-- resets up before it spends one, which Anthropic often turns down (issue #8);
-- OMP does not pass that reason on. After a try that got past the first lookup it
-- turns others away for a minute.
local function refusal(said: string, target: string): string
	if string.find(said, "saved resets unavailable", 1, true)
		or string.find(said, "couldn't load this account's saved resets", 1, true)
	then
		local provider = if string.find(target, "anthropic/", 1, true) == 1 then "Anthropic" else "OpenAI"
		return `{provider} check failed. Try again in a minute.`
	elseif string.find(said, "try again in a minute", 1, true) then
		return "OMP waits a minute between tries. Try again then."
	end
	return "OMP refused it"
end

-- Spends one saved reset. This cannot be undone: call it only for a click that
-- confirmed this very reset. The reason is for the card, so it holds none of
-- OMP's own words, which name accounts.
function quota.spendReset(target: string, creditId: string, before: Before, callback: (outcome: Outcome, reason: string?) -> ())
	local key = attemptKey(target, creditId)
	verdicts[key] = nil
	local function mark(settlesAt: number?, sure: boolean): boolean
		local open = attempts()
		open[key] = if settlesAt
			then {
				target = target, credit = creditId, settlesAt = settlesAt, sure = sure,
				remaining = before.remaining, limitId = before.limitId, used = before.used, resetsAt = before.resetsAt,
			}
			else nil :: any
		return keep(open)
	end
	if not mark(os.time() * 1000 + SPEND_TIMEOUT_MS, false) then
		tern.timer(0, function()
			callback("refused", "could not write to disk")
		end)
		return
	end
	run("omp", { "usage", "reset", target .. ":" .. creditId, "--no-extensions" }, SPEND_TIMEOUT_MS, function(exit)
		if not exit then
			mark(nil, false)
			callback("refused", "omp is not installed on this host")
			return
		end
		local said = string.lower(exit.stderr .. exit.stdout)
		if exit.timed_out or exit.status < 0 then
			mark(os.time() * 1000 + LATE_MS, false)
			callback("unknown")
		elseif exit.status == 0 then
			mark(os.time() * 1000, true)
			callback("spent")
		elseif string.find(said, "nothing was spent", 1, true) or string.find(said, "nothing to reset", 1, true) then
			mark(nil, false)
			callback("refused", refusal(said, target))
		else
			mark(os.time() * 1000 + LATE_MS, false)
			callback("unknown")
		end
	end)
end

return quota
