local quota = {}

-- A banked reset: which limits it clears (nil when the provider does not say).
type SavedReset = {
	id: string,
	usable: boolean,
	clears: { string }?,
	expiresAt: number?,
}

-- One recorded reading of a limit, oldest first in a history.
export type Reading = { at: number, used: number }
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
	creditExpiries: { number }?,
	savedResets: { SavedReset }?,
	-- What `omp usage reset` takes to spend one of this account's resets.
	resetTarget: string?,
	status: string?,
	limitId: string?,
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

local function parseCreditExpiries(provider: string, details: { unknown }): { number }?
	local now = os.time() * 1000
	local expiries: { number }? = nil
	for _, detail in ipairs(details) do
		if type(detail) ~= "table" then
			continue
		end
		local status = detail.status
		if provider == "anthropic" then
			-- OMP counts unexpired grants with remaining resets even when not redeemable now.
			local remaining = finiteNumber(detail.remainingCount)
			if not remaining or remaining < 1 or remaining % 1 ~= 0
				or (status ~= "available" and status ~= "unavailable" and status ~= "paused")
			then
				continue
			end
		elseif status ~= "available" and status ~= nil then
			-- OMP's Codex report only includes available credits and allows an omitted status.
			continue
		end

		local expiry = parseExpiry(detail.expiresAt)
		if expiry and expiry > now then
			expiries = expiries or {}
			table.insert(expiries, expiry)
		end
	end
	if expiries then
		table.sort(expiries)
	end
	return expiries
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
		})
	end
	return saved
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
		local saved = if credits and credits > 0 then savedResets(provider, resetCredits.credits) else nil
		local credentialId = if type(report.metadata) == "table" then finiteNumber(report.metadata.credentialId) else nil
		local resetTarget = if credentialId and credentialId > 0 and credentialId % 1 == 0
			then string.format("%s/%d", provider, credentialId) else nil
		local measuredAt = finiteNumber(report.fetchedAt)
		local creditExpiries =
			if credits and credits > 0 and type(resetCredits.credits) == "table"
				then parseCreditExpiries(provider, resetCredits.credits)
				else nil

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
					creditExpiries = creditExpiries,
					savedResets = saved,
					resetTarget = resetTarget,
					limitId = if type(limit.id) == "string" then limit.id else nil,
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
				credits = credits,
				creditExpiries = creditExpiries,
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

-- Runs omp with `args`; `done` always comes later, never from this call.
local function run(args: { string }, timeoutMs: number, done: (stdout: string?, reason: string?) -> ())
	local argv = { "omp", table.unpack(args) }
	local options = { timeout_ms = timeoutMs }
	local function onExit(result)
		if result.timed_out then
			done(nil, "omp timed out")
		elseif result.status ~= 0 then
			done(nil, "omp failed (exit " .. result.status .. ")")
		else
			done(result.stdout, nil)
		end
	end

	-- Spawning raises synchronously.
	if pcall(tern.process.run, argv, options, onExit) then
		return
	end
	local profile = profileExecutable()
	if profile then
		argv[1] = profile
		if pcall(tern.process.run, argv, options, onExit) then
			return
		end
	end
	tern.timer(0, function()
		done(nil, "omp is not installed on this host")
	end)
end

function quota.fetch(callback: Callback)
	run({ "usage", "--json", "--no-extensions" }, 30000, function(stdout, reason)
		if stdout then
			callback(parseUsage(stdout))
		else
			callback(nil, reason)
		end
	end)
end

function quota.historyKey(provider: string, email: string?, limitId: string?): string
	return provider .. "\0" .. string.lower(email or "") .. "\0" .. (limitId or "")
end

function quota.fetchHistory(callback: (history: History?) -> ())
	run({ "usage", "--history", "--days", "7", "--json", "--no-extensions" }, 30000, function(stdout)
		local decoded, payload = pcall(tern.json.decode, stdout or "")
		if not decoded or type(payload) ~= "table" or type(payload.entries) ~= "table" then
			callback(nil)
			return
		end
		local history: History = {}
		for _, entry in ipairs(payload.entries) do
			local at = if type(entry) == "table" then finiteNumber(entry.recordedAt) else nil
			local used = if at then finiteNumber(entry.usedFraction) else nil
			if at and used and type(entry.provider) == "string" and type(entry.email) == "string" then
				local key = quota.historyKey(entry.provider, entry.email, entry.limitId)
				local readings = history[key]
				if not readings then
					readings = {}
					history[key] = readings
				end
				table.insert(readings, { at = at, used = math.clamp(used, 0, 1) })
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

-- Spends one saved reset. This cannot be undone: call it only for a click that
-- confirmed this very reset.
function quota.spendReset(target: string, creditId: string, callback: (ok: boolean, reason: string?) -> ())
	run({ "usage", "reset", target .. ":" .. creditId }, 60000, function(stdout, reason)
		callback(stdout ~= nil, reason)
	end)
end

return quota
