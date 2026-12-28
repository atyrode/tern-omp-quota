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
local function one(rows)
	return model.accounts(rows, now)[1]
end
local function same(actual, expected, what)
	assert(actual == expected, `{what}: expected {expected}, got {actual}`)
end

-- The fullest limit sets the state, whatever its length; the longest one leads.
same(one({ row(1, "7d", 0.68, 151, 168) }).state, "available", "under 90%")
same(one({ row(1, "5h", 0.2, 1, 5), row(1, "7d", 0.4, 60, 168) }).binding.name, "7d", "the fuller")
same(one({ row(1, "5h", 0.5, 4, 5), row(1, "7d", 0.4, 151, 168) }).binding.name, "5h", "the fuller, shorter one")
same(one({ row(1, "7d", 0.9, 60, 168) }).state, "low", "90%")
same(one({ row(1, "7d", 0.8, 60, 168, { status = "warning" }) }).state, "low", "OMP warns")
local spent = one({ row(1, "5h", 1, 2, 5, { status = "exhausted" }), row(1, "7d", 1, 60, 168, { status = "exhausted" }) })
same(spent.state, "spent", "spent")
same(spent.backAt, now + 60 * HOUR, "back when the last spent window resets")
same(one({ row(1, "7d", 0.99, 60, 168), row(1, "5h", 1, 2, 5, { status = "exhausted" }) }).binding.name, "5h", "a spent one before a fuller week")

local both = one({ row(1, "5h", 0.95, 1, 5), row(1, "7d", 0.4, 60, 168), row(1, "fable", 0.99, 60, 168, { tier = "fable" }) })
same(both.main.name .. " " .. both.short.name .. " " .. both.binding.name, "7d 5h 5h", "the week leads, the 5h limit sets the state")
same(both.state, "low", "by the 5h limit")
same(one({ row(1, "7d", 0.4, 60, 168), row(1, "5h", 0.2, 1, 5) }).short.name, "5h", "in any order")
same(one({ row(1, "7d", 0.4, 60, 168) }).short, nil, "no second mark without a short limit")
same(one({ row(1, "5h", 0.4, 1, 5) }).main.name, "5h", "a short limit leads when it is the only one")

-- A window that reset after it was read says nothing.
local past = one({ row(1, "5h", 1, -1, 5, { measuredAt = now - 4 * HOUR, status = "exhausted" }), row(1, "7d", 0.3, 60, 168) })
same(past.state, "available", "a spent window that has reset since")
same(past.windows[1].level, "unknown", "reset since it was read")

-- Quota about to be lost: much of it unused, and its reset near.
local function unused(used, hours, span, extra)
	local share = one({ row(1, "7d", used, hours, span, extra) }).unused
	return if share then math.round(share * 100) else nil
end
same(unused(0.29, 8, 168), 71, "a week that ends today")
same(unused(0.29, 40, 168), nil, "not near yet")
same(unused(0.75, 8, 168), nil, "little left")
same(unused(0.45, 54, 720), 55, "a month that ends in two days")
same(unused(0.1, 8, 168, { tier = "fable" }), nil, "one model's limit")
same(unused(0.2, 0.5, 5), nil, "a 5h limit comes back anyway")
same(unused(0.2, -0.1, 168, { measuredAt = now }), nil, "its reset has passed")
same(one({ row(1, "7d", 0.29, 8, 168), row(1, "5h", 1, 2, 5, { status = "exhausted" }) }).unused, nil, "not usable now anyway")

-- Extra usage and model tiers never stop an account that has a shared limit.
same(one({ row(1, "7d", 0.2, 60, 168), row(1, "extra", 1, 60, 168, { shared = false, status = "exhausted" }) }).state, "available", "spent extra usage")
same(one({ row(1, "7d", 0.2, 60, 168), row(1, "fable", 1, 60, 168, { tier = "fable", status = "exhausted" }) }).state, "available", "spent tier")
-- An account that only has such a limit is judged on it.
same(one({ row(1, "cap", 1, 60, 168, { tier = "credits", status = "exhausted" }) }).state, "spent", "only a tier")
-- OMP's own word on a full limit wins.
same(one({ row(1, "7d", 1, 60, 168, { status = "warning" }) }).state, "low", "full, still served")
local silent = row(1, "7d", 1, 60, 168)
silent.status = nil
same(one({ silent }).state, "spent", "full, and OMP says nothing")
same(one({ row(1, "7d", 0.4, 60, 168, { used = false, status = "exhausted" }) }).state, "spent", "exhausted without a figure")
same(one({ row(1, "7d", 0.1, 60, 168, { blocked = true }) }).state, "blocked", "refused by its organisation")

-- What a saved reset clears, by name, and the limit that tells later whether it
-- was used.
local function saved(clears)
	return one({ row(1, "7d", 0.8, 60, 168, { credits = 1, savedResets = { { id = "a", usable = true, clears = clears } } }),
		row(1, "fable", 0, 60, 168, { tier = "fable" }) }).savedResets[1]
end
same(table.concat(saved({ "7d", "fable" }).clears, ","), "7d,Fable", "cleared windows by name")
same(saved({ "7d", "fable" }).watch.name, "7d", "the fullest limit it clears")
same(saved({ "fable" }).watch.name, "Fable", "never one it leaves alone")

same(model.percent(0.996), "99%", "nearly spent is not 100%")
same(model.percent(0.001), "1%", "barely used is not 0%")
print("model: ok")
