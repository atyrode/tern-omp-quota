-- luau tests/model.luau
local model = require("../model")

local HOUR, DAY = 3600000, 86400000
local now = 1000 * DAY

local function row(account, limitId, used, resetHours, spanHours, extra)
	local result = {
		provider = "anthropic", account = account, accountEmail = "one@example.com", label = limitId, limitId = limitId,
		used = used, resetsAt = now + resetHours * HOUR, spanMs = spanHours * HOUR, measuredAt = now, status = "ok",
	}
	for key, value in extra or {} do
		result[key] = value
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
-- A window that has barely begun projects nothing.
same(one({ row(1, "7d", 0.05, 167, 168) }).state, "ready", "barely begun")

-- A spent model tier leaves the account usable; a spent shared window does not.
same(one({ row(1, "7d", 0.2, 60, 168), row(1, "fable", 1, 60, 168, { tier = "fable" }) }).state, "ready", "spent tier")
local spent = one({ row(1, "5h", 1, 2, 5), row(1, "7d", 1, 60, 168) })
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
-- A fall is a reset, never negative spending.
same(math.round(100 * model.spent({ { at = 1, used = 0.9 }, { at = 2, used = 0.1 }, { at = 3, used = 0.3 } }, 0, 9)), 20, "spent over a reset")

-- A saved reset is a way out only when it clears what blocks the account.
local function saved(clears, usable)
	return one({ row(1, "7d", 1, 60, 168, { credits = 1, savedResets = { { id = "a", usable = usable, clears = clears } } }),
		row(1, "fable", 0, 60, 168, { tier = "fable", credits = 1 }) })
end
same(saved({ "7d", "fable" }, true).rescue ~= nil, true, "clears the binding window")
same(table.concat(saved({ "7d", "fable" }, true).savedResets[1].clears, ","), "7d,Fable", "cleared windows by name")
same(saved({ "fable" }, true).rescue, nil, "clears another window")
same(saved({ "7d" }, false).rescue, nil, "not usable now")

same(model.percent(0.996), "99%", "nearly spent is not 100%")
same(model.percent(0.001), "1%", "barely used is not 0%")
print("model: ok")
