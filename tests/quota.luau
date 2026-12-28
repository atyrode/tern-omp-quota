-- Run by tests/unit.sh, which puts `tern` (a stand-in for Tern's host API) and
-- the real `quota` in front of this file.
local HOUR = 3600000
local now = os.time() * 1000

local function same(actual, expected, what)
	assert(actual == expected, `{what}: expected {expected}, got {actual}`)
end
-- Answers the next omp call with `exit` and returns the arguments it was given.
local function answer(exit)
	local call = table.remove(calls, 1)
	local full = { status = 0, stdout = "", stderr = "", timed_out = false }
	for key, value in exit do
		full[key] = value
	end
	call.done(full)
	return table.concat(call.argv, " ")
end
local function json(payload)
	table.insert(payloads, payload)
	return { stdout = "payload " .. #payloads }
end

local function report(name, org, extra)
	local result = {
		provider = "anthropic", fetchedAt = now,
		metadata = { accountId = "acct-" .. name, email = "One@example.com", orgId = org, credentialId = 7 },
		limits = {
			{ id = "anthropic:7d", label = "Claude 7 Day", status = "ok", scope = { shared = true },
				window = { durationMs = 168 * HOUR, resetsAt = now + 60 * HOUR }, amount = { usedFraction = 0.2 } },
			{ id = "anthropic:extra", label = "Claude Extra Usage", status = "exhausted", scope = {}, amount = { usedFraction = 1 } },
		},
		resetCredits = { availableCount = 1, credits = {
			{ id = "launch-1", remainingCount = 1, usable = true, status = "available", clears = { "anthropic:7d" } },
			{ id = "--help", remainingCount = 1, usable = true, status = "available" },
			{ id = "gone", remainingCount = 0, usable = true, status = "redeemed" },
		} },
	}
	for key, value in extra or {} do
		result[key] = value
	end
	return result
end
local function read(payload)
	local rows, reason, signedOut
	local count = 0
	quota.fetch(function(...)
		count += 1
		rows, reason, signedOut = ...
	end)
	same(count, 0, "a reading never comes synchronously")
	answer(json(payload))
	same(count, 1, "one reading per call")
	return rows, reason, signedOut
end

-- What one account says.
local rows, _, signedOut = read({ reports = { report("a", "org-1") }, disabledCredentials = { { provider = "anthropic", email = "two@example.com" } } })
same(#rows, 2, "rows")
same(rows[1].shared, true, "a shared limit")
same(rows[2].shared, false, "extra usage is not shared")
same(rows[1].resetTarget, "anthropic/7", "reset target")
same(#rows[1].savedResets, 1, "only resets that are left, by a safe id")
same(signedOut[1].email, "two@example.com", "signed-out login")
same(read({ reports = { report("a", "org-1") }, orgPolicyRejectedAccounts = {
	{ provider = "anthropic", accountId = "acct-a", email = "one@example.com", orgId = "org-1" } } })[1].blocked, true, "refused by policy")

-- Failures say why and never raise.
local function failing(exit)
	local reason
	quota.fetch(function(got, why)
		assert(got == nil, "a failure gives no rows")
		reason = why
	end)
	answer(exit)
	return reason
end
same(failing({ status = 1 }), "omp failed (exit 1)", "exit code")
same(failing({ status = -1, timed_out = true }), "omp timed out", "timeout")
same(failing({ stdout = "not json" }), "OMP returned invalid usage JSON.", "bad JSON")

-- The policy names one organisation of an address, not all of them.
same(read({ reports = { report("a", "org-2") }, orgPolicyRejectedAccounts = {
	{ provider = "anthropic", accountId = "acct-a", email = "one@example.com", orgId = "org-1" } } })[1].blocked, false, "another organisation")
same(read({ reports = { report("a", "org-1", { metadata = { email = "one@example.com", credentialId = 1.5 } }) } })[1].resetTarget, nil, "bad credential id")
-- Spending: what is known afterwards decides whether it may be offered again.
local BEFORE = { remaining = 1, limitId = "anthropic:7d", used = 0.8, resetsAt = now + 60 * HOUR }
local function spend(exit, before)
	local outcome, reason
	quota.spendReset("anthropic/7", "launch-1", before or BEFORE, function(...) outcome, reason = ... end)
	same(outcome, nil, "never synchronous")
	same(answer(exit), "omp usage reset anthropic/7:launch-1 --no-extensions", "command")
	return outcome, reason
end
-- The reset's row in a later reading: `left` of it, with the week at `used`.
local function reading(fetchedAt, used, left, extra)
	local result = report("a", "org-1", { fetchedAt = fetchedAt })
	result.limits[1].amount.usedFraction = used
	result.resetCredits.credits[1].remainingCount = left
	for key, value in extra or {} do
		result[key] = value
	end
	local saved = read({ reports = { result } })[1].savedResets
	return saved and saved[1]
end
local function verdict()
	return quota.verdict("anthropic/7", "launch-1")
end
local later = now + 10 * 60000
same(reading(now, 0.8, 1).settling, false, "nothing tried")
same(reading(now, 0.8, 1, { resetCredits = { availableCount = 1, credits = {
	{ id = "launch-1", remainingCount = 1, usable = false } } } }).usable, false, "not usable now")

local outcome, reason = spend({ status = 1, stderr = "one@example.com: launch-9 comes first.\nNothing was spent.\n" })
same(outcome, "refused", "refused")
same(reason, "OMP refused it", "no account in the reason")
same(reading(now, 0.8, 1).settling, false, "a refused reset is still there")
same(spend({ status = 1, stderr = "nothing to reset" }), "refused", "nothing to reset")

local UNKNOWN = { status = 1, stderr = "couldn't confirm whether the reset applied" }
same(spend(UNKNOWN), "unknown", "unconfirmed")
same(reading(now - 1000, 0.8, 1).settling, true, "not offered before a later reading")
same(verdict(), "unknown", "an older reading tells nothing")
same(reading(now + 5000, 0.8, 1).settling, true, "nor does one taken just after omp gave up")
same(reading(later, 0.81, 1).settling, false, "offered again once a later reading shows nothing changed")
same(verdict(), "refused", "it was not used")

-- OMP can repeat an old list of resets in a new reading; the limit tells.
spend(UNKNOWN)
same(reading(later, 0.02, 1).settling, true, "the limit was cleared, whatever the list says")
same(verdict(), "spent", "used, by its limit")
same(reading(later, 0.03, nil, { resetCredits = { availableCount = 0, credits = {} } }), nil, "gone from the list")
same(next(store.resetAttempts), nil, "settled")
-- One of several gone.
spend(UNKNOWN, { remaining = 2, limitId = "anthropic:7d", used = 0.8, resetsAt = now + 60 * HOUR })
same(reading(later, 0.8, 1).settling, false, "the other one can be offered")
same(verdict(), "spent", "used, by its count")
-- A reading without a list of resets settles nothing by itself.
spend(UNKNOWN)
same(reading(later, 0.8, 1, { resetCredits = false }), nil, "no list")
same(verdict(), "unknown", "no list, and the limit did not fall")
-- Once the limit reset by itself, its fall proves nothing.
spend(UNKNOWN, { remaining = 1, limitId = "anthropic:7d", used = 0.8, resetsAt = later - 1 })
same(reading(later, 0, 1).settling, false, "a natural reset is no proof")

same(spend({ status = 0, timed_out = true }), "unknown", "timeout")
same(spend({ status = -1, stderr = "nothing was spent" }), "unknown", "killed")
same(spend({ status = 0 }), "spent", "spent")
same(reading(later, 0.8, 1).settling, true, "confirmed, so a list that still has it is old")
same(verdict(), "spent", "confirmed")

-- A reload in the middle of an attempt: only the mark on disk is left.
store = {}
quota.spendReset("anthropic/7", "launch-1", BEFORE, function() end)
quota.spendReset("anthropic/8", "launch-1", BEFORE, function() end)
quota.spendReset("anthropic/7", "launch-2", BEFORE, function() end)
table.clear(calls)
same(reading(now + 1000, 0.8, 1).settling, true, "after a reload, while omp may still run")
local open = 0
for _ in store.resetAttempts do open += 1 end
same(open, 3, "one mark per account and reset")
-- An attempt that cannot be recorded is not made.
broken = true
quota.spendReset("anthropic/7", "launch-1", BEFORE, function(got) outcome = got end)
same(#calls, 0, "no omp call without a mark")
same(outcome, "refused", "nothing was used")

-- Google AI Ultra: one allowance for the calendar month, which OMP gives no length.
broken = false
store = {}
local function allowance(resetsAt)
	return read({ reports = { { provider = "google-ai-ultra", fetchedAt = now,
		metadata = { accountId = "acct-g", email = "one@example.com", credentialId = 9 },
		limits = { { id = "monthly", label = "Monthly allowance", status = "ok", scope = {},
			window = { id = "monthly", resetsAt = resetsAt }, amount = { usedFraction = 0.4 } } } } } })[1]
end
local march = allowance(os.time({ year = 2027, month = 3, day = 1, hour = 8 }) * 1000)
same(march.spanMs, 28 * 24 * HOUR, "February's length")
same(march.monthly, true, "a calendar month")
same(march.shared, true, "one allowance for every model")
same(allowance(os.time({ year = 2027, month = 1, day = 1, hour = 8 }) * 1000).spanMs, 31 * 24 * HOUR, "over the new year")
same(allowance(os.time({ year = 2027, month = 3, day = 31, hour = 8 }) * 1000).spanMs, 31 * 24 * HOUR, "from February's last day")
same(allowance(0).spanMs, nil, "no month before the first one")
same(allowance(-62135596800000).spanMs, nil, "no date at all")

-- Antigravity: a second program beside OMP, which never holds OMP's reading back.
agyInstalled = true
local function beside(exit)
	local got, out, times = nil, nil, 0
	quota.fetch(function(all, _, signed)
		got, out, times = all, signed, times + 1
	end)
	same(answer(json({ reports = { report("a", "org-1") } })), "omp usage --json --no-extensions", "OMP's command")
	same(times, 0, "waits for both")
	same(answer(exit), "agy --log-file /dev/null usage --json", "Antigravity's command")
	same(times, 1, "one reading for both")
	same(got[1].provider, "anthropic", "OMP's accounts are there whatever Antigravity said")
	local found = {}
	for _, line in got do
		if line.provider == "antigravity" then
			table.insert(found, line)
		end
	end
	return found, out
end
local function bucket(id, window, left, reset)
	return { id = id, window = window, remaining_fraction = left, reset_time = reset }
end
local function usage(...)
	return json({ status = "SUCCESS", command = { data = { groups = {
		{ name = "Gemini Models", buckets = { ... } },
		{ name = "Claude and GPT models", buckets = { bucket("3p-weekly", "weekly", 0.06, "2027-01-04T03:42:33Z") } },
	} } } })
end
local found, out = beside({ status = 1, stderr = "network is unreachable" })
same(#found .. " " .. found[1].status .. found[1].label, "1 unknown", "never read: says that there is no reading")
same(found[1].detail, "Gemini models · agy failed (exit 1)", "and why")
same(beside({ stdout = "not json" })[1].detail, "Gemini models · agy gave no quota", "an answer without the quota")
found, out = beside({ status = 1, stderr = "Error: Please sign in to view account usage." })
same(#found .. " " .. out[1].name, "0 Antigravity", "signed out")
found = beside(usage(bucket("gemini-weekly", "weekly", 0.85, "2027-01-02T21:51:20Z"), bucket("gemini-5h", "5h", 0.39, "2026-12-29T02:57:25Z")))
same(#found, 2, "only the Gemini limits")
same(math.round(found[1].used * 100) .. " " .. math.round(found[2].used * 100), "15 61", "what is left, turned into what is used")
same(found[1].spanMs .. " " .. found[2].spanMs, 168 * HOUR .. " " .. 5 * HOUR, "their lengths")
same(found[1].resetsAt, os.time({ year = 2027, month = 1, day = 2, hour = 21, min = 51, sec = 20 }) * 1000, "when it resets")
same(#beside({ status = 1, stderr = "network is unreachable" }), 2, "a failure keeps the last reading for a while")
same(#beside({ stdout = "not json" }), 2, "so does an answer that cannot be read")
same(#beside(usage(bucket("gemini-weekly", "weekly", 1, nil), bucket("gemini-5h", "5h", 1, nil))), 1, "a 5h window that has not started")
local lost
quota.fetch(function(all, why) lost = tostring(all) .. " " .. why end)
answer({ status = 1 })
answer(usage(bucket("gemini-weekly", "weekly", 0.85, nil)))
same(lost, "nil omp failed (exit 1)", "OMP's failure still counts")
print("quota: ok")
