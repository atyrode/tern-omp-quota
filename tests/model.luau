-- luau tests/model.luau
local model = require("../model")

local HOUR, DAY = 3600000, 86400000
local now = 1000 * DAY

local function row(account, limitId, used, resetHours, spanHours, extra)
	local result = {
		provider = "anthropic", account = account, accountEmail = "one@example.com", label = limitId, limitId = limitId, shared = true,
		used = used, resetsAt = now + resetHours * HOUR, spanMs = spanHours * HOUR, measuredAt = now, status = "ok",
	}
	for key, value in extra or {} do
		result[key] = if value == false and key == "used" then nil else value
	end
	return result
end
local function one(rows, readings)
	return model.accounts(rows, now, readings and function() return readings end)[1]
end
local function same(actual, expected, what)
	assert(actual == expected, `{what}: expected {expected}, got {actual}`)
end

-- 68% gone in the first 17 hours of a week is running out, not fine.
local fast = one({ row(1, "7d", 0.68, 151, 168) })
same(fast.state, "running", "fast week")
same(model.estimate(fast.binding.runsOutAt - now), "about 8h", "fast week estimate")
-- The same share late in the week is on pace.
same(one({ row(1, "7d", 0.68, 50, 168) }).state, "ready", "on pace")
-- A window that has barely begun projects nothing, however fast it started.
same(one({ row(1, "7d", 0.3, 163, 168) }).state, "ready", "barely begun")
-- Nearly spent, a small lead over the clock is enough to say when.
local short = one({ row(1, "5h", 0.9, 0.7, 5), row(1, "7d", 0.4, 117.6, 168) })
same(short.binding.name, "5h", "nearly spent 5h first")
same(model.estimate(short.binding.runsOutAt - now), "about 30m", "nearly spent 5h estimate")
-- The reading's own time counts, not the clock's.
local old = one({ row(1, "7d", 0.68, 141, 168, { measuredAt = now - 10 * HOUR }) })
same(old.binding.runsOutAt, now, "an old reading may have run dry already")

-- After a reset in the middle of the week, the pace is the one since.
local restarted = {
	{ at = now - 100 * HOUR, used = 0.9 }, { at = now - 38 * HOUR, used = 0.95 }, { at = now - 37 * HOUR, used = 0.02 },
}
local again = one({ row(1, "7d", 0.64, 58, 168) }, restarted)
same(again.state, "running", "pace since a reset inside the window")
same(model.estimate(again.binding.runsOutAt - now), "about 21h", "estimate since a reset")
same(one({ row(1, "7d", 0.64, 58, 168) }).state, "ready", "without readings, the window's own pace")

-- A window that reset after it was read says nothing.
local past = one({ row(1, "5h", 1, -1, 5, { measuredAt = now - 4 * HOUR, status = "exhausted" }), row(1, "7d", 0.3, 60, 168) })
same(past.state, "ready", "a spent window that has reset since")
same(past.windows[1].level, "unknown", "reset since it was read")

-- Extra usage and model tiers never stop an account that has a shared limit.
same(one({ row(1, "7d", 0.2, 60, 168), row(1, "extra", 1, 60, 168, { shared = false, status = "exhausted" }) }).state, "ready", "spent extra usage")
-- An account that only has such a limit is judged on it.
same(one({ row(1, "cap", 1, 60, 168, { tier = "credits", status = "exhausted" }) }).state, "spent", "only a tier")
-- OMP's own word on a full limit wins, and nothing is left to estimate.
local served = one({ row(1, "7d", 1, 60, 168, { status = "warning" }) })
same(served.state, "low", "full, still served")
same(served.binding.runsOutAt, nil, "no estimate for a full limit")
local silent = row(1, "7d", 1, 60, 168)
silent.status = nil
same(one({ silent }).state, "spent", "full, and OMP says nothing")
-- A small lead over the clock is not running out; the soonest to stop binds,
-- then the fuller.
same(one({ row(1, "7d", 0.5, 92.4, 168) }).state, "ready", "five points ahead")
same(one({ row(1, "5h", 0.5, 4, 5), row(1, "7d", 0.68, 151, 168) }).binding.name, "5h", "the soonest to run dry")
same(one({ row(1, "5h", 0.2, 1, 5), row(1, "7d", 0.4, 60, 168) }).binding.name, "7d", "the fuller")
same(one({ row(1, "7d", 0.4, 60, 168, { used = false, status = "exhausted" }) }).state, "spent", "exhausted without a figure")
same(one({ row(1, "7d", 0.1, 60, 168, { blocked = true }) }).state, "blocked", "refused by its organisation")
same(one({ row(1, "7d", 0.96, 1, 168) }).state, "low", "nearly spent")

-- A spent model tier leaves the account usable; a spent shared window does not.
same(one({ row(1, "7d", 0.2, 60, 168), row(1, "fable", 1, 60, 168, { tier = "fable", status = "exhausted" }) }).state, "ready", "spent tier")
local spent = one({ row(1, "5h", 1, 2, 5, { status = "exhausted" }), row(1, "7d", 1, 60, 168, { status = "exhausted" }) })
same(spent.state, "spent", "spent")
same(spent.backAt, now + 60 * HOUR, "back when the last spent window resets")

-- A month has no pace of its own: recorded readings give it one.
local month = { row(1, "30d", 0.85, 542, 720) }
same(one(month).state, "ready", "month without history")
local week = {}
for day = 0, 7 do
	table.insert(week, { at = now - (7 - day) * DAY, used = 0.23 + 0.62 * day / 7 })
end
same(one(month, week).state, "running", "month with history")
same(model.estimate(one(month, week).binding.runsOutAt - now), "about 41h", "month estimate")
-- A day at least, and only spending since the last reset.
same(one(month, { { at = now - 6 * DAY, used = 0.84 } }).state, "ready", "month with hardly any spending")
same(one(month, { { at = now - 20 * HOUR, used = 0.2 } }).state, "ready", "month with less than a day of readings")
local fresh = { { at = now - 6 * DAY, used = 1 }, { at = now - 2 * DAY, used = 1 }, { at = now - 1.9 * DAY, used = 0 } }
same(model.estimate(one({ row(1, "30d", 0.4, 542, 720) }, fresh).binding.runsOutAt - now), "about 3d", "month since its reset")
same(one({ row(1, "30d", 0.4, 40, 720) }, fresh).state, "ready", "month that lasts until its reset")

-- What a reading shows after a reset was all spent since.
local function spentOf(readings)
	return math.round(100 * model.spent(readings, 0, 9))
end
same(spentOf({ { at = 1, used = 0.9 }, { at = 2, used = 0.1 }, { at = 3, used = 0.3 } }), 30, "spent over a fall")
same(spentOf({ { at = 1, used = 0.5, resetsAt = 2 }, { at = 3, used = 0.6 } }), 60, "spent over a reset that hides no fall")
same(spentOf({ { at = 1, used = 0.52 }, { at = 3, used = 0.51 } }), 0, "a one-point correction is no reset")

-- A saved reset is a way out only when it lets the account go on.
local function saved(clears, extra, more)
	local reset = { id = "a", usable = true, clears = clears }
	for key, value in extra or {} do
		reset[key] = value
	end
	local full = { credits = 1, savedResets = { reset }, resetTarget = "anthropic/1", status = "exhausted" }
	return one({ row(1, "7d", 1, 60, 168, full), row(1, "fable", 0, 60, 168, { tier = "fable" }), more })
end
same(saved({ "7d", "fable" }).rescue ~= nil, true, "clears the binding window")
same(table.concat(saved({ "7d", "fable" }).savedResets[1].clears, ","), "7d,Fable", "cleared windows by name")
same(saved({ "fable" }).rescue, nil, "clears another window")
same(saved({ "7d" }, { usable = false }).rescue, nil, "not usable now")
same(one({ row(1, "7d", 1, 60, 168, { status = "exhausted", savedResets = { { id = "a", usable = true, clears = { "7d" } } } }) }).rescue, nil, "no way to use it")
same(saved({ "7d", "fable" }).savedResets[1].watch.name, "7d", "watches the fullest limit it clears")
same(saved({ "fable" }).savedResets[1].watch.name, "Fable", "never one it leaves alone")
same(saved({ "7d" }, { settling = true }).rescue, nil, "maybe already used")
same(saved({ "7d" }, { expiresAt = now - 1 }).rescue, nil, "expired")
same(saved({ "7d" }, nil, row(1, "5h", 1, 2, 5, { status = "exhausted" })).rescue, nil, "leaves another spent window")
local two = row(1, "7d", 1, 60, 168, { status = "exhausted", resetTarget = "anthropic/1", savedResets = {
	{ id = "late", usable = true, clears = { "7d" }, expiresAt = now + 9 }, { id = "soon", usable = true, clears = { "7d" }, expiresAt = now + 5 },
} })
same(one({ two }).rescue.id, "soon", "soonest to expire first")

same(model.percent(0.996), "99%", "nearly spent is not 100%")
same(model.percent(0.001), "1%", "barely used is not 0%")
print("model: ok")
