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
		credits = 1, resetTarget = "anthropic/" .. account, logins = { account },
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

-- A saved reset shows on the line while it can be used, and opens the account.
local function mark()
	return find("^a%-").actions[2]
end
same(mark().label, "1 saved reset", "a reset to use")
click(find("^a%-"), "saved")
same(find("^r%-"), nil, "the mark closes the opened account")
click(find("^a%-"), "saved")
same(find("^r%-").actions[1].id, "ask", "and opens it")
widget.update({ row(1, "spent", { savedResets = { { id = "secret-credit", usable = false, remaining = 1, settling = false } } }) }, nil, {})
same(mark(), nil, "none that can be used now")
widget.update({ row(1, "spent") }, nil, {})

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
same(mark(), nil, "nor marked")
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
same(view().tone .. view().text, "idle", "the icon alone while there is quota")
widget.update({ row(1, "spent"), row(2, "low") }, nil)
same(view().tone, "idle-low", "only nearly used up ones left")
widget.update({ row(1, "spent") }, nil, {})
same(view().tone, "idle-empty", "nothing left")

-- Nothing on the card is a forecast.
widget.update({ row(1, "available", { used = 0.68, resetsAt = now + 151 * HOUR + 30000 }) }, nil, {})
same(find("^a%-").text, "resets in 6d7h", "only when it resets")

-- The pie: how much of the window has passed, whatever its length.
widget.update({ row(1, "available", { resetsAt = now + 42 * HOUR }) }, nil, {})
same(find("^a%-").chart.marks[1].title, "75% of the 7d window has passed", "the week's pie")
same(find("^a%-").chart.series[1].value, 0, "no slim bar without a 5h limit")

-- Quota about to be lost: a sign that says so, in the opened account too.
widget.update({ row(1, "available", { used = 0.29, resetsAt = now + 8 * HOUR + 30000 }) }, nil, {})
local sign = "71% of this week's quota is unused and is lost in 8h"
same(find("^a%-").chart.marks[2].title, sign, "on hover")
same(find("^a%-").tone, "accent", "in its own color")
if not find("^d%-") then
	click(find("^a%-"), "open")
end
same(find("^d%-unused").text, sign, "in the opened account")

-- The week leads; the 5h limit is a second mark, and is named when it is why.
local function beside(used, status, weekUsed, weekStatus)
	local five = { label = "Claude 5 Hour", limitId = "anthropic:5h", spanMs = 5 * HOUR, used = used, status = status, resetsAt = now + 2 * HOUR + 30000 }
	widget.update({ row(1, "available", five), row(1, "available", { used = weekUsed or 0.3, status = weekStatus or "ok", resetsAt = now + 60 * HOUR + 30000 }) }, nil, {})
	return find("^a%-")
end
local line = beside(0.4, "ok")
same(line.label .. " " .. line.text, "30% resets in 2d12h", "the week")
same(line.meter .. " " .. line.chart.series[1].value, "0.3 0.4", "both amounts")
line = beside(0.95, "warning")
same(line.label .. " " .. line.text .. " " .. line.tone, "30% 5h resets in 2h warn", "nearly used up by the 5h limit")
assert(string.find(line.id, "-short-", 1, true), "the week keeps its calm ink")
same(line.chart.marks[1].title, "60% of the 5h window has passed", "the pie of the time it shows")
line = beside(1, "exhausted")
same(line.text .. " " .. line.tone, "5h back in 2h error", "used up by the 5h limit")
same(view().tone, "idle-empty", "and the icon says so")
line = beside(1, "exhausted", 1, "exhausted")
same(line.text, "back in 2d12h", "both used up: the last one back")
widget.update({ row(1, "spent", { label = "Claude 5 Hour", limitId = "anthropic:5h", spanMs = 5 * HOUR, resetsAt = now + 4 * HOUR + 30000 }),
	row(1, "spent", { resetsAt = now + HOUR + 30000 }) }, nil, {})
same(find("^a%-").text, "5h back in 4h", "also when that is the 5h limit")
line = beside(1, "exhausted", 0.93, "warning")
assert(string.find(line.id, "-short-", 1, true), "a week nearly used up is not shown as used up")

-- Google's two: the month's allowance, and Antigravity by its own name.
local function google(provider, extra)
	extra.provider, extra.credits, extra.savedResets, extra.resetTarget = provider, 0, {}, "none"
	return row(1, "available", extra)
end
local antigravity = google("antigravity", { accountName = "Antigravity", detail = "Gemini models", accountKey = "agy" })
antigravity.accountEmail = nil
widget.update({ antigravity, google("google-ai-ultra", { monthly = true, spanMs = 744 * HOUR, used = 0.4, resetsAt = now + 48 * HOUR + 30000 }) }, nil)
line = find("^a%-antigravity%-w7d%-")
same(line.actions[1].label .. " " .. line.label, "Antigravity 10%", "Antigravity's line")
same(find("^a%-google%-ai%-ultra%-w1mo%-").chart.marks[2].title, "60% of this month's quota is unused and is lost in 2d", "the month's sign")
click(line, "open")
same(find("^d%-top").text, "Antigravity · Gemini models", "what the line is of")
same(find("^d%-none"), nil, "it has no saved resets to speak of")

-- The switch: moves the account at once, tells OMP, and says when that failed.
table.clear(calls)
policies = {}
local function pooled(account, paused, extra)
	extra = extra or {}
	extra.paused, extra.identity = paused, { email = `user{account}@example.com`, orgId = "org" }
	return row(account, "available", extra)
end
local function named(name)
	for _, item in view().card do
		if item.actions and item.actions[1].label == name then
			return item
		end
	end
	return nil
end
local function written()
	return payloads[tonumber(string.match(calls[1].argv[5], "%d+"))]
end
local OK = { status = 0, stdout = "", stderr = "", timed_out = false }
widget.update({ pooled(1, false), pooled(2, false, { resetsAt = now + 8 * HOUR }) }, nil)
same(named("user1").actions[2].id .. " " .. tostring(named("user1").actions[2].selected), "pool true", "on")
same(named("user1").actions[3].id, "saved", "beside the saved reset's mark")
local before = refreshes
click(named("user2"), "pool")
same(view().tone, "idle", "one is left")
same(find("^g%-paused").label, "used last", "says what a pause is")
same(named("user2").tone, "muted", "steps back")
same(#named("user2").chart.marks, 1, "without the sign of unused quota")
same(#calls, 1, "tells OMP once")
-- Clicks while OMP is being told go together in the next call.
click(named("user1"), "pool")
same(view().tone, "idle-empty", "paused accounts do not count")
click(named("user2"), "pool")
same(#calls, 1, "one call at a time")
policies = written()
table.remove(calls, 1).done(OK)
same(#calls .. " " .. #written() .. " " .. written()[1].account.email, "1 1 user1@example.com", "the last word on each")
same(refreshes, before, "not read again before the last call")
policies = written()
table.remove(calls, 1).done(OK)
same(refreshes, before + 1, "then read again")
same(tostring(named("user1").actions[2].selected) .. " " .. tostring(named("user2").actions[2].selected), "false true", "as switched")
click(named("user1"), "pool")
table.remove(calls, 1).done({ status = 1, stdout = "", stderr = "user1@example.com", timed_out = false })
same(find("^notice").text, "Account not switched: omp failed (exit 1)", "says so")
same(named("user1").actions[2].selected, false, "and stays as it was")
scan(view())
widget.update({ pooled(1, nil) }, nil)
same(named("user1").actions[2].id, "saved", "no switch for an only account")

-- However many accounts there are, a paused one can be resumed.
local many = {}
for account = 1, 25 do
	table.insert(many, pooled(account, account == 7))
end
widget.update(many, nil)
same(named("user7").actions[2].selected, false, "a paused account among many")
assert(#view().card <= 32, "at most 32 rows")

-- The bar speaks for the account of the chat on screen.
local function five(account, used, status)
	return row(account, "available", { label = "Claude 5 Hour", limitId = "anthropic:5h", spanMs = 5 * HOUR, used = used, status = status, resetsAt = now + 2 * HOUR })
end
widget.update({ five(1, 0.79, "ok"), row(1, "available", { used = 0.47 }), row(2, "low"), five(3, 0.95, "warning"), row(3, "available", { used = 0.3 }), row(4, "unknown"), row(5, "available", { used = 0.2, logins = { 5, 50 } }) }, nil)
local function bar(credentialId, provider)
	widget.follow(credentialId and { provider = provider or "anthropic", credentialId = credentialId })
	local shown = view()
	return `{shown.icon} {shown.text} {shown.value} {shown.tone}`
end
same(bar(1), "provider-anthropic user1 47% · 5h 79% 0.47 calm", "both limits")
same(bar(2), "provider-anthropic user2 95% 0.95 low", "nearly used up")
same(bar(3), "provider-anthropic user3 30% · 5h 95% 0.3 low-short", "by the 5h limit: the fill stays calm")
same(bar(4), "provider-anthropic user4 — nil idle", "no reading: no bar to fill")
same(bar(50), "provider-anthropic user5 20% 0.2 calm", "another login of the same account")
same(bar(9), "gauge  nil idle", "a login the reading does not have")
same(bar(1, "openai-codex"), "gauge  nil idle", "the same number of another provider")
same(bar(nil), "gauge  nil idle", "no chat on screen")
bar(1)
scan(view())
widget.update(nil, "omp timed out")
assert(string.find(view().text, "user1 47%% · 5h 79%% · .+ old"), "an old reading says so")
print("widget: ok")
