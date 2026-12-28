local quota = {}

local ATTEMPTS_KEY = "resetAttempts"
local ATTEMPT_KEPT_MS = 86400000
local SPEND_TIMEOUT_MS = 90000

-- A banked reset: which limits it clears (nil when the provider does not say).
type SavedReset = {
	id: string,
	usable: boolean,
	clears: { string }?,
	expiresAt: number?,
	-- Spending it was tried and no later reading says yet whether it went.
	settling: boolean,
}

-- One recorded reading of a limit, oldest first in a history.
export type Reading = { at: number, used: number, resetsAt: number? }
export type History = { [string]: { Reading } }

type Row = {
	provider: string,
	account: number,
	accountKey: string?,
	accountEmail: string?,
	label: string,
	used: number?,
	resetsAt: number?,
	credits: number?,
	savedResets: { SavedReset }?,
	-- What `omp usage reset` takes to spend one of this account's resets.
	resetTarget: string?,
	status: string?,
	limitId: string?,
	-- This limit's readings in a `History`.
	historyKey: string?,
	-- Whether it stops everything the account does, not one model or extra usage.
	shared: boolean,
	-- The organisation's policy refuses this account, whatever its quota.
	blocked: boolean,
	tier: string?,
	spanMs: number?,
	measuredAt: number?,
}

type SignedOut = { provider: string, email: string? }

type Callback = (rows: { Row }?, reason: string?, signedOut: { SignedOut }?) -> ()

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
	if provider ~= "anthropic" and provider ~= "openai-codex" then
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
	if provider == "anthropic" and accountId then
		-- A Claude account can hold several org-scoped subscriptions.
		stableKey = prefix .. "account\0" .. accountId .. "\0" .. (orgId or "")
	elseif provider == "openai-codex" then
		local workspace = accountId or orgId
		-- This ID identifies a ChatGPT workspace, not an individual seat.
		if workspace and normalized then
			stableKey = prefix .. "workspace\0" .. workspace .. "\0" .. normalized
		end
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

-- When each attempt to spend a reset is over, by its mark: a reading taken
-- later says whether it went. Kept on disk, so a reload in the middle of one
-- cannot offer it again.
local function attempts(): { [string]: number }
	local ok, stored = pcall(tern.kv.get, ATTEMPTS_KEY)
	local open: { [string]: number } = {}
	if ok and type(stored) == "table" then
		local oldest = os.time() * 1000 - ATTEMPT_KEPT_MS
		for key, settlesAt in stored do
			if type(key) == "string" and finiteNumber(settlesAt) and settlesAt > oldest then
				open[key] = settlesAt
			end
		end
	end
	return open
end

local function savedResets(provider: string, details: unknown, target: string?, measuredAt: number?): { SavedReset }
	local saved: { SavedReset } = {}
	if type(details) ~= "table" then
		return saved
	end
	local open = attempts()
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
			settling = target ~= nil and (measuredAt or 0) <= (open[attemptKey(target, id)] or -1),
		})
	end
	return saved
end

-- OMP names an account in its history by every identity it knows of it, so two
-- subscriptions under one address stay apart.
local function historyOwner(provider: string, metadata: any): string?
	local account, email, org = metadata.accountId, metadata.email, metadata.orgId
	local parts = { "oauth" }
	if type(account) == "string" and account ~= "" then
		table.insert(parts, "account:" .. account)
	end
	if type(email) == "string" and email ~= "" then
		table.insert(parts, "email:" .. email)
	end
	if type(org) == "string" and org ~= "" then
		table.insert(parts, "org:" .. org)
	end
	return if #parts > 1 then provider .. "\0" .. string.lower(table.concat(parts, "|")) else nil
end

local function policyKey(provider: string, identity: any): string
	return table.concat({ provider, tostring(identity.accountId), string.lower(tostring(identity.email)), tostring(identity.orgId) }, "\0")
end

local function parseUsage(stdout: string): ({ Row }?, string?, { SignedOut }?)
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
		local measuredAt = finiteNumber(report.fetchedAt)
		local saved = if credits and credits > 0
			then savedResets(provider, resetCredits.credits, resetTarget, measuredAt) else nil
		local owner = historyOwner(provider, metadata)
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
					limitId = limitId,
					historyKey = if owner and limitId then owner .. "\0" .. limitId else nil,
					shared = type(limit.scope) == "table" and limit.scope.shared == true,
					blocked = blocked,
					status = status,
					tier = if type(tier) == "string" and tier ~= "" then tier else nil,
					spanMs = if spanMs and spanMs > 0 then spanMs else nil,
					measuredAt = measuredAt,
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
				status = entry.status or "unknown",
				measuredAt = measuredAt,
			})
		end
	end

	local signedOut: { SignedOut } = {}
	if type(payload.disabledCredentials) == "table" then
		for _, credential in ipairs(payload.disabledCredentials) do
			if type(credential) == "table" and type(credential.provider) == "string" then
				table.insert(signedOut, {
					provider = credential.provider,
					email = if emailIdentity(credential.email) then credential.email else nil,
				})
			end
		end
	end

	if #rows == 0 and #signedOut == 0 then
		return nil, "OMP reported no Anthropic or OpenAI quota windows."
	end
	return rows, nil, signedOut
end

local function profileExecutable(): string?
	local user = tern.getenv("USER") or tern.getenv("LOGNAME")
	if user and string.match(user, "^[%w_][%w_.-]*$") then
		local path = "/etc/profiles/per-user/" .. user .. "/bin/omp"
		if tern.fs.exists(path) then
			return path
		end
	end
	return nil
end

type Exit = { status: number, stdout: string, stderr: string, timed_out: boolean }

-- Runs omp with `args`; `done` always comes later, never from this call. No
-- exit means that omp could not be started.
local function run(args: { string }, timeoutMs: number, done: (exit: Exit?) -> ())
	local argv = { "omp", table.unpack(args) }
	local options = { timeout_ms = timeoutMs }

	-- Spawning raises synchronously.
	if pcall(tern.process.run, argv, options, done) then
		return
	end
	local profile = profileExecutable()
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

local function failure(exit: Exit?): string?
	if not exit then
		return "omp is not installed on this host"
	elseif exit.timed_out then
		return "omp timed out"
	elseif exit.status ~= 0 then
		return "omp failed (exit " .. exit.status .. ")"
	end
	return nil
end

function quota.fetch(callback: Callback)
	run({ "usage", "--json", "--no-extensions" }, 30000, function(exit)
		local reason = failure(exit)
		if exit and not reason then
			callback(parseUsage(exit.stdout))
		else
			callback(nil, reason)
		end
	end)
end

function quota.fetchHistory(callback: (history: History?) -> ())
	run({ "usage", "--history", "--days", "7", "--json", "--no-extensions" }, 30000, function(exit)
		local decoded, payload = pcall(tern.json.decode, if exit and not failure(exit) then exit.stdout else "")
		if not decoded or type(payload) ~= "table" or type(payload.entries) ~= "table" then
			callback(nil)
			return
		end
		local history: History = {}
		for _, entry in ipairs(payload.entries) do
			if type(entry) ~= "table" or type(entry.provider) ~= "string" or type(entry.accountKey) ~= "string"
				or type(entry.limitId) ~= "string"
			then
				continue
			end
			local at, used = finiteNumber(entry.recordedAt), finiteNumber(entry.usedFraction)
			if at and used then
				local key = entry.provider .. "\0" .. string.lower(entry.accountKey) .. "\0" .. entry.limitId
				local readings = history[key]
				if not readings then
					readings = {}
					history[key] = readings
				end
				table.insert(readings, { at = at, used = math.clamp(used, 0, 1), resetsAt = finiteNumber(entry.resetsAt) })
			end
		end
		for _, readings in history do
			table.sort(readings, function(a, b)
				return a.at < b.at
			end)
		end
		callback(history)
	end)
end

-- spent: it is gone. refused: OMP says that it is still there. unknown: it may
-- be gone, so it is not offered again before a later reading.
export type Outcome = "spent" | "refused" | "unknown"

-- The last line OMP wrote, which says why.
local function lastLine(text: string): string?
	local last: string? = nil
	for line in string.gmatch(text, "[^\r\n]+") do
		if string.find(line, "%S") then
			last = string.match(line, "^%s*(.-)%s*$")
		end
	end
	return last
end

-- Spends one saved reset. This cannot be undone: call it only for a click that
-- confirmed this very reset.
function quota.spendReset(target: string, creditId: string, callback: (outcome: Outcome, reason: string?) -> ())
	local key = attemptKey(target, creditId)
	local function mark(settlesAt: number?): boolean
		local open = attempts()
		open[key] = settlesAt :: any
		return (pcall(tern.kv.set, ATTEMPTS_KEY, open))
	end
	if not mark(os.time() * 1000 + SPEND_TIMEOUT_MS) then
		tern.timer(0, function()
			callback("refused", "nothing was used: could not write to disk")
		end)
		return
	end
	run({ "usage", "reset", target .. ":" .. creditId, "--no-extensions" }, SPEND_TIMEOUT_MS, function(exit)
		local said = if exit then lastLine(exit.stderr) or lastLine(exit.stdout) else nil
		local lower = string.lower(said or "")
		if exit and exit.status == 0 and not exit.timed_out then
			mark(os.time() * 1000)
			callback("spent", nil)
		elseif not exit or (not exit.timed_out and exit.status > 0
			and (string.find(lower, "nothing was spent", 1, true) or string.find(lower, "nothing to reset", 1, true)))
		then
			mark(nil)
			callback("refused", said or failure(exit))
		else
			mark(os.time() * 1000)
			callback("unknown", said or failure(exit))
		end
	end)
end

return quota
