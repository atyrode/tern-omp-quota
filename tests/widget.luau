-- Run by tests/unit.sh after the stand-in host and the real quota, model and
-- widget. Names are made up.
local HOUR = 3600000
local now = os.time() * 1000

local function same(actual, expected, what)
	assert(actual == expected, `{what}: expected {expected}, got {actual}`)
end
local function row(account, state, extra)
	local shapes = {
		available = { used = 0.1, status = "ok" },
		low = { used = 0.95, status = "warning", hours = 2 }, spent = { used = 1, status = "exhausted" },
		blocked = { used = 0.1, status = "ok", blocked = true }, unknown = { status = "unknown" },
	}
	local shape = shapes[state]
	local result = {
		provider = "anthropic", account = account, accountKey = "key-" .. account, accountEmail = `user{account}@example.com`,
		label = "Claude 7 Day", limitId = "anthropic:7d", shared = true, blocked = shape.blocked == true, used = shape.used,
		status = shape.status, spanMs = 168 * HOUR, resetsAt = now + (shape.hours or 60) * HOUR, measuredAt = now,
		credits = 1, resetTarget = "anthropic/" .. account,
		savedResets = { { id = "secret-credit", usable = true, clears = { "anthropic:7d" }, remaining = 1, settling = false } },
	}
	for key, value in extra or {} do
		result[key] = value
	end
	return result
end
local refreshes = 0
widget.register(function() refreshes += 1 end)
local function view()
	return offered.render()
end
local function find(pattern)
	for _, line in view().card do
		if line.id and string.find(line.id, pattern) then
			return line
		end
	end
	return nil
end
local function click(line, act)
	return handlers.widget_action({ widget = "usage", row = line.id, act = act })
end

-- Any mix of states draws, whatever the order they come in.
local STATES = { "available", "low", "spent", "blocked", "unknown" }
math.randomseed(1)
for _ = 1, 500 do
	local rows = {}
	for account = 1, math.random(1, 14) do
		table.insert(rows, row(account, STATES[math.random(#STATES)], { used = nil }))
	end
	widget.update(rows, nil, {})
	assert(#view().card <= 32, "at most 32 rows")
end

-- No durable id reaches the card.
widget.update({ row(1, "spent") }, nil, {})
click(find("^a%-"), "open")
local function scan(value)
	if type(value) == "table" then
		for key, item in value do scan(key) scan(item) end
	elseif type(value) == "string" then
		for _, secret in { "secret-credit", "anthropic/", "key-1" } do
			assert(not string.find(value, secret, 1, true), "the card shows " .. secret)
		end
	end
end
scan(view())

-- One confirmed click spends once; a double click on the first button does not.
local ask = find("^r%-")
same(ask.actions[1].id, "ask", "offers the reset")
click(ask, "ask")
local question = find("%-ask")
same(question.actions[1].id, "use", "asks first")
click(question, "use")
same(#calls, 0, "a second click right away does nothing")
clock += 1000
click(question, "use")
same(table.concat(calls[1].argv, " "), "omp usage reset anthropic/1:secret-credit --no-extensions", "spends it")
click(question, "use")
same(#calls, 1, "once")
same(find("%-busy").actions, nil, "no button while it runs")
table.remove(calls, 1).done({ status = 1, stdout = "", stderr = "user1@example.com anthropic/1:launch-9. Nothing was spent.", timed_out = false })
same(refreshes, 1, "reads again at once")
same(find("%-failed").text, "Reset not used: OMP refused it", "says so in its own words")
same(find("%-failed").actions[1].id, "ask", "and offers it again")

-- Unconfirmed: not offered, and the next reading's word is taken.
click(find("%-failed"), "ask")
clock += 1000
click(find("%-ask"), "use")
table.remove(calls, 1).done({ status = -1, stdout = "", stderr = "", timed_out = true })
same(find("%-done").text, "This reset may have been used. Waiting for a newer reading.", "unconfirmed")
same(find("%-done").actions, nil, "not offered")
widget.update(nil, "omp timed out")
same(find("%-done").actions, nil, "nor after a failed reading")

local _, attempt = next(store.resetAttempts)
same(attempt.used, 1, "remembers how full the limit was")
same(attempt.limitId, "anthropic:7d", "and which limit")
local real = quota.verdict
quota.verdict = function() return "spent" end
widget.update({ row(1, "available", { credits = 0, savedResets = {} }) }, nil, {})
same(find("%-done").text, "Reset used: it cleared 7d", "the next reading's word")
quota.verdict = real

-- A question lapses, and an old row does nothing.
widget.update({ row(3, "spent") }, nil, {})
click(find("^a%-"), "open")
click(find("^r%-"), "ask")
local lapsed = find("%-ask")
clock += 1000
click(lapsed, "cancel")
same(click(lapsed, "use"), false, "a cancelled question")
same(#calls, 0, "spends nothing")

-- The emptiest first, the fullest last, and the bar counts them.
widget.update({ row(1, "spent"), row(2, "low"), row(3, "available", { used = 0.5 }), row(4, "available") }, nil, {})
local names = {}
for _, line in view().card do
	if line.id and string.find(line.id, "^a%-") then
		table.insert(names, line.actions[1].label .. " " .. line.label)
	end
end
same(table.concat(names, ", "), "user4 10%, user3 50%, user2 95%, user1 100%", "from empty to full")
same(view().text, "2 available · 1 nearly used up", "the bar")
widget.update({ row(1, "spent") }, nil, {})
same(view().text, "1 used up", "nothing left")

-- Nothing on the card is a forecast.
widget.update({ row(1, "available", { used = 0.68, resetsAt = now + 151 * HOUR + 30000 }) }, nil, {})
same(find("^a%-").text, "resets in 6d7h", "only when it resets")
print("widget: ok")
