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

-- Two subscriptions under one address keep their own history.
local both = read({ reports = { report("a", "org-1"), report("a", "org-2") } })
local history
local function entry(org, used, extra)
	local result = { provider = "anthropic", accountKey = "oauth|account:acct-a|email:one@example.com|org:" .. org,
		limitId = "anthropic:7d", recordedAt = now, usedFraction = used }
	for key, value in extra or {} do
		result[key] = value
	end
	return result
end
quota.fetchHistory(function(got) history = got end)
answer(json({ entries = { entry("org-1", 0.2), entry("org-2", 0.8), entry("org-1", 0.3, { limitId = true }), false } }))
same(history[both[1].historyKey][1].used, 0.2, "first subscription")
same(history[both[3].historyKey][1].used, 0.8, "second subscription")
same(#history[both[1].historyKey], 1, "a malformed entry is skipped")

-- Spending: what is known afterwards decides whether it may be offered again.
local function spend(exit)
	local outcome, reason
	quota.spendReset("anthropic/7", "launch-1", function(...) outcome, reason = ... end)
	same(outcome, nil, "never synchronous")
	same(answer(exit), "omp usage reset anthropic/7:launch-1 --no-extensions", "command")
	return outcome, reason
end
local function settling(fetchedAt)
	return read({ reports = { report("a", "org-1", { fetchedAt = fetchedAt }) } })[1].savedResets[1].settling
end
local later = now + 10 * 60000
same(settling(now), false, "nothing tried")
local outcome, reason = spend({ status = 1, stderr = "checking\nNot offered now: nothing was spent.\n" })
same(outcome, "refused", "refused")
same(reason, "Not offered now: nothing was spent.", "omp's own words")
same(settling(now), false, "a refused reset is still there")
same(spend({ status = 1, stderr = "couldn't confirm whether the reset applied" }), "unknown", "unconfirmed")
same(settling(now - 1000), true, "not offered before a later reading")
same(settling(later), false, "offered again once a later reading still has it")
same(spend({ status = -1, timed_out = true }), "unknown", "timeout")
same(spend({ status = -1 }), "unknown", "killed")
same(spend({ status = 0 }), "spent", "spent")
same(settling(now - 1000), true, "an older reading may still list it")
-- A reload in the middle of an attempt: only the mark on disk is left.
store = {}
quota.spendReset("anthropic/7", "launch-1", function() end)
table.remove(calls, 1)
same(settling(now), true, "after a reload")
-- An attempt that cannot be recorded is not made.
local before = #calls
broken = true
quota.spendReset("anthropic/7", "launch-1", function(got) outcome = got end)
same(#calls, before, "no omp call without a mark")
same(outcome, "refused", "nothing was used")
print("quota: ok")
