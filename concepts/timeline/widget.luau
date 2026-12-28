--!strict
-- "When?": each account's quota laid on one time axis, and how fast it went.
local model = require('./model')

local widget = {}

local WIDGET_ID = "usage"
local PIN_STORE_KEY = "pinnedAccount"
local MAX_CARD_ROWS = 32
local HOUR = 3600000
local DAY = 24 * HOUR
local WEEK = 7 * DAY
-- Tern's sparkline is this many samples wide.
local SAMPLES = 40
local SAMPLE = DAY / SAMPLES
-- A reading this old is called out.
local STALE = 10 * 60000

local PROVIDERS = {
	{ id = "anthropic", name = "Claude", icon = "provider-anthropic" },
	{ id = "openai-codex", name = "OpenAI", icon = "provider-openai-codex" },
}

type Gap = { from: number, to: number }
type Event = { kind: "back" | "dry" | "reset" | "none", at: number }
type Lane = {
	account: model.Account,
	gaps: { Gap },
	event: Event,
}
-- One account's spending: a week of days, and the last day in the steps of the
-- bar's sparkline.
type Spend = { days: { number }, recent: { number }, window: string }

local rows: { any }? = nil
local signedOut: { any } = {}
local failure: string? = nil
local readAt: number? = nil

local entries: { any }? = nil
local historyFailed = false

local tab = "ahead"
local opened: string? = nil
local pinnedKey: string? = nil
local view: WidgetView = { text = "Reading quota…", tone = "muted" }
local targets: { [string]: { act: string, account: string, key: string? } } = {}
local salt = tostring(tern.now()) .. ":" .. tostring(math.random())

---- words ------------------------------------------------------------------

local function localOffset(ms: number): number
	local seconds = ms // 1000
	-- `os.time` reads a date table as UTC, so local fields give the offset.
	return (os.time(os.date("*t", seconds) :: any) - seconds) * 1000
end

local function midnightAfter(ms: number): number
	local offset = localOffset(ms)
	return ((ms + offset) // DAY + 1) * DAY - offset
end

local function weekday(ms: number): string
	return os.date("%a", ms // 1000) :: string
end

local function date(ms: number): string
	return (os.date("%b ", ms // 1000) :: string) .. tostring(tonumber(os.date("%d", ms // 1000) :: string))
end

-- "Sun 14:00" within the next six days, "Jan 18" past it.
local function moment(at: number, now: number): string
	if at < midnightAfter(now) + 6 * DAY then
		return weekday(at) .. os.date(" %H:%M", at // 1000) :: string
	end
	return date(at)
end

-- "in 8h16m" today, else the day.
local function when(at: number, now: number): string
	return if at - now < DAY then "in " .. model.span(at - now) else moment(at, now)
end

local function windowUse(window: model.Window): string
	return if window.used then model.percent(window.used) .. " used" else "no reading"
end

---- time -------------------------------------------------------------------

local function gapOf(window: model.Window, now: number): Gap?
	if window.level == "error" then
		return { from = now, to = window.resetsAt or math.huge }
	elseif window.runsOutAt and window.resetsAt then
		return { from = window.runsOutAt, to = window.resetsAt }
	end
	return nil
end

local function merge(gaps: { Gap }): { Gap }
	table.sort(gaps, function(a, b)
		return a.from < b.from
	end)
	local merged: { Gap } = {}
	for _, gap in gaps do
		local last = merged[#merged]
		if last and gap.from <= last.to then
			last.to = math.max(last.to, gap.to)
		else
			table.insert(merged, { from = gap.from, to = gap.to })
		end
	end
	return merged
end

local function laneOf(account: model.Account, now: number): Lane
	local gaps: { Gap } = {}
	for _, window in account.windows do
		local gap = if window.tiered then nil else gapOf(window, now)
		if gap and gap.to > now then
			table.insert(gaps, gap)
		end
	end
	gaps = merge(gaps)
	local first = gaps[1]
	local binding = account.binding
	local event: Event
	if not binding then
		event = { kind = "none", at = math.huge }
	elseif first and first.from <= now + 60000 then
		event = { kind = "back", at = first.to }
	elseif first then
		event = { kind = "dry", at = first.from }
	else
		event = { kind = "reset", at = binding.resetsAt or math.huge }
	end
	return { account = account, gaps = gaps, event = event }
end

local function nearlySpent(lane: Lane): boolean
	return lane.event.kind == "reset" and lane.account.state == "low"
end

local function eventWords(lane: Lane, now: number): (string, string?)
	local event = lane.event
	if event.kind == "back" then
		return if event.at == math.huge then "spent" else "back " .. when(event.at, now), "error"
	elseif event.kind == "dry" then
		local soon = event.at - now < 2 * DAY
		return "dry " .. (if soon then "in " .. model.span(event.at - now) else moment(event.at, now)), "warn"
	elseif event.kind == "none" then
		return "no reading", "muted"
	end
	local binding = lane.account.binding :: model.Window
	if nearlySpent(lane) then
		local used = model.percent(binding.used or 1) .. " used"
		return if event.at == math.huge then used else used .. " · " .. model.span(event.at - now), "warn"
	end
	return if event.at == math.huge then windowUse(binding) else "resets " .. when(event.at, now), nil
end

-- The first stretch within the week when none of these accounts has quota.
local function coverage(lanes: { Lane }, now: number): (string, string?)
	local known: { Lane } = {}
	for _, lane in lanes do
		if lane.account.binding then
			table.insert(known, lane)
		end
	end
	if #known == 0 then
		return "No account can be read", "warn"
	end
	local starts = {}
	for _, lane in known do
		for _, gap in lane.gaps do
			table.insert(starts, math.max(now, gap.from))
		end
	end
	table.sort(starts)
	for _, start in starts do
		if start >= now + WEEK then
			break
		end
		local ends = math.huge
		for _, lane in known do
			local inside: number? = nil
			for _, gap in lane.gaps do
				if gap.from <= start + 60000 and start < gap.to then
					inside = gap.to
				end
			end
			if not inside then
				ends = -1
				break
			end
			ends = math.min(ends, inside)
		end
		if ends >= 0 then
			local untilWords = if ends == math.huge then "" else " to " .. moment(ends, now)
			if start <= now + 60000 then
				return "All spent" .. (if ends == math.huge then "" else " until " .. moment(ends, now)), "error"
			end
			return "All dry " .. moment(start, now) .. untilWords, "warn"
		end
	end
	return "Covered all week", nil
end

---- spending ---------------------------------------------------------------

-- The longest untiered window is the one whose climb measures spending.
local function spendWindows(): { [string]: { label: string, window: string, account: string } }
	local longest: { [string]: any } = {}
	for _, row in rows or {} do
		if row.accountEmail and not row.tier and row.spanMs then
			local account = row.provider .. ":" .. row.account
			if not longest[account] or row.spanMs > longest[account].spanMs then
				longest[account] = row
			end
		end
	end
	local claims: { [string]: number } = {}
	for _, row in longest do
		local key = row.provider .. "\0" .. string.lower(row.accountEmail)
		claims[key] = (claims[key] or 0) + 1
	end
	local wanted = {}
	for account, row in longest do
		local key = row.provider .. "\0" .. string.lower(row.accountEmail)
		-- Two subscriptions under one address cannot be told apart in the history.
		if claims[key] == 1 then
			wanted[key] = {
				label = row.label,
				window = string.format("%dd", row.spanMs // DAY),
				account = account,
			}
		end
	end
	return wanted
end

local function spending(now: number): { [string]: Spend }
	local wanted = spendWindows()
	local series: { [string]: { any } } = {}
	for _, entry in entries or {} do
		if type(entry) ~= "table" or type(entry.email) ~= "string" or type(entry.provider) ~= "string"
			or type(entry.usedFraction) ~= "number" or type(entry.recordedAt) ~= "number"
		then
			continue
		end
		local key = entry.provider .. "\0" .. string.lower(entry.email)
		local want = wanted[key]
		if not want or entry.label ~= want.label then
			continue
		end
		local id = key .. "\0" .. tostring(entry.accountId) .. "\0" .. tostring(entry.limitId)
		local list = series[id]
		if not list then
			list = {}
			series[id] = list
		end
		table.insert(list, { account = want.account, window = want.window, at = entry.recordedAt, used = entry.usedFraction })
	end
	-- Seven calendar days ending today.
	local tomorrow = midnightAfter(now)
	local result: { [string]: Spend } = {}
	for _, list in series do
		table.sort(list, function(a, b)
			return a.at < b.at
		end)
		local first = list[1]
		local spend = result[first.account]
		if not spend then
			spend = { days = table.create(7, 0), recent = table.create(SAMPLES, 0), window = first.window }
			result[first.account] = spend
		end
		for i = 2, #list do
			-- A fall is a reset, not spending.
			local rise = list[i].used - list[i - 1].used
			if rise > 0 then
				local day = 7 - (tomorrow - list[i].at - 1) // DAY
				if day >= 1 and day <= 7 then
					spend.days[day] += rise
				end
				-- Spread the rise over the time between its two readings.
				local from, to = list[i - 1].at, math.max(list[i].at, list[i - 1].at + 1)
				for step = 1, SAMPLES do
					local start = now - DAY + (step - 1) * SAMPLE
					local overlap = math.min(to, start + SAMPLE) - math.max(from, start)
					if overlap > 0 then
						spend.recent[step] += rise * overlap / (to - from)
					end
				end
			end
		end
	end
	return result
end

---- rows -------------------------------------------------------------------

local function share(fraction: number): string
	return string.format("%d%%", if fraction > 0 then math.max(1, math.round(fraction * 100)) else 0)
end

local function hashed(text: string): string
	return string.sub(tern.sha256(salt .. ":" .. text), 1, 32)
end

local function button(row: WidgetCardRow, act: string, label: string, account: model.Account, selected: boolean?)
	local id = row.id :: string
	targets[id] = { act = act, account = account.id, key = account.key }
	row.actions = row.actions or {}
	table.insert(row.actions :: any, { id = act, label = label, selected = selected })
end

local function axisRow(now: number): WidgetCardRow
	local first = midnightAfter(now) - now
	local series: { any } = { { value = first / WEEK, title = "" } }
	for day = 1, 6 do
		table.insert(series, { value = 1 / 7, title = weekday(now + first + (day - 1) * DAY + HOUR) })
	end
	local rest = DAY - first
	table.insert(series, {
		value = rest / WEEK,
		title = if rest > 0.7 * DAY then weekday(now + first + 6 * DAY + HOUR) else "",
	})
	return { id = "axis", label = "now", chart = { series = series, max = 1 } }
end

local function segments(lane: Lane, gaps: { Gap }, now: number): { any }
	local horizon = now + WEEK
	local series: { any } = {}
	local cursor = now
	local attention = nearlySpent(lane) or lane.event.kind == "dry"
	local function add(to: number, tone: string?, title: string)
		if to > cursor then
			table.insert(series, { value = (to - cursor) / WEEK, tone = tone, title = title })
			cursor = to
		end
	end
	if not lane.account.binding then
		add(horizon, "accent", "No reading")
		return series
	end
	local refill = (lane.account.binding :: model.Window).resetsAt
	for index, gap in gaps do
		local from = math.min(gap.from, horizon)
		local warned = attention and index == 1
		add(from, if warned then "warn" else nil,
			if gap.from < horizon then "Quota until " .. moment(gap.from, now) else "Quota all week")
		add(math.min(gap.to, horizon), "muted",
			if gap.to == math.huge then "Spent" else "Nothing left until " .. moment(gap.to, now))
	end
	if cursor < horizon then
		if nearlySpent(lane) and refill and refill < horizon then
			add(refill, "warn", "Nearly spent until " .. moment(refill, now))
		end
		add(horizon, if nearlySpent(lane) and not refill then "warn" else nil, "Expected to have quota")
	end
	return series
end

local function laneRow(id: string, lane: Lane, gaps: { Gap }, resetsAt: number?, now: number): WidgetCardRow
	local marks: { any } = { { value = (midnightAfter(now) - now) / WEEK, tone = "muted" } }
	if resetsAt and resetsAt > now and resetsAt < now + WEEK then
		table.insert(marks, { value = (resetsAt - now) / WEEK, title = "Resets " .. moment(resetsAt, now) })
	end
	return { id = id, chart = { series = segments(lane, gaps, now), marks = marks, max = 1 } }
end

local function savedResets(account: model.Account, now: number): string?
	if account.resets == 0 then
		return nil
	end
	local text = string.format("%d saved %s", account.resets, if account.resets == 1 then "reset" else "resets")
	if account.usableResets == 0 then
		text ..= ", not usable now"
	end
	local expiry = account.resetExpiries[1]
	if expiry then
		text ..= " · " .. (if account.resets == 1 then "expires" else "first expires") .. " in " .. model.span(expiry - now)
	end
	return text
end

local function detailRows(card: { WidgetCardRow }, lane: Lane, now: number)
	local account = lane.account
	local index = 0
	local function add(label: string?, text: string, tone: string?): WidgetCardRow
		index += 1
		local row: WidgetCardRow = { id = "detail." .. index, label = label, text = text, tone = tone }
		table.insert(card, row)
		return row
	end
	for _, window in account.windows do
		local text = windowUse(window)
		local tone: string? = nil
		if window.level == "error" then
			tone = "error"
			if window.resetsAt then
				text ..= " · back " .. when(window.resetsAt, now)
			end
		elseif window.runsOutAt then
			tone = "warn"
			text ..= " · dry " .. when(window.runsOutAt, now)
			if window.resetsAt then
				text ..= " · resets " .. when(window.resetsAt, now)
			end
		else
			if window.level == "warn" then
				tone = "warn"
			end
			if window.resetsAt then
				text ..= " · resets " .. when(window.resetsAt, now)
			end
		end
		add(window.name, text, tone)
	end
	local measured = account.measuredAt
	local age = if measured then "Measured " .. model.span(now - measured) .. " ago" else "Never measured"
	-- Saved resets share the line with the pin button; the age takes it otherwise.
	local saved = savedResets(account, now)
	if saved and (not measured or now - measured >= STALE) then
		add(nil, age, "warn")
	end
	local last = add(nil, saved or age, if saved then nil else "muted")
	if account.key then
		local pinned = account.key == pinnedKey
		last.id = "detail.pin." .. hashed(account.id)
		button(last, if pinned then "unpin" else "pin", if pinned then "Unpin" else "Pin to status bar", account)
	end
end

local function aheadRows(card: { WidgetCardRow }, groups: { any }, now: number)
	table.insert(card, axisRow(now))
	local left = 0
	for _, group in groups do
		left += #group.lanes
	end
	for _, group in groups do
		if #card >= MAX_CARD_ROWS - 4 then
			break
		end
		local words, tone = coverage(group.lanes, now)
		table.insert(card, { id = "group." .. group.provider.id, heading = true, text = group.provider.name,
			label = words, tone = tone })
		for _, lane in group.lanes do
			local account = lane.account
			local open = opened == (account.key or account.id)
			-- A lane, its notes and, when open, its details stay together.
			if #card >= MAX_CARD_ROWS - (if open then #account.windows + 7 else 5) then
				break
			end
			left -= 1
			local pinned = account.key ~= nil and account.key == pinnedKey
			local binding = account.binding
			local row = laneRow("lane." .. (if pinned then "pin." else "") .. hashed(account.id), lane, lane.gaps,
				binding and binding.resetsAt, now)
			row.text, row.tone = eventWords(lane, now)
			button(row, "open", account.name, account, open)
			table.insert(card, row)
			-- A model family with its own limit gets a line only when that limit bites.
			for _, window in account.windows do
				local gap = if window.tiered then gapOf(window, now) else nil
				if gap and gap.from < now + WEEK then
					local gaps = table.clone(lane.gaps)
					table.insert(gaps, gap)
					local sub = laneRow("sub." .. window.name .. "." .. hashed(account.id), lane, merge(gaps),
						window.resetsAt, now)
					sub.label = window.name
					sub.text = if gap.from <= now + 60000
						then (if gap.to == math.huge then "spent" else "back " .. when(gap.to, now))
						else "dry " .. when(gap.from, now)
					sub.tone = if gap.from <= now + 60000 then "error" else "warn"
					table.insert(card, sub)
				end
			end
			local saved = savedResets(account, now)
			if saved and not open and (lane.event.kind == "back" or lane.event.kind == "dry" or nearlySpent(lane)) then
				table.insert(card, { id = "note." .. hashed(account.id), text = saved })
			end
			if open then
				detailRows(card, lane, now)
			end
		end
		for index, login in group.signedOut do
			if #card >= MAX_CARD_ROWS - 3 then
				break
			end
			local name = if login.email then string.match(login.email, "^[^@]+") or login.email else "Login"
			table.insert(card, {
				id = "out." .. group.provider.id .. index,
				label = name,
				text = "signed out",
				tone = "warn",
				chart = { series = { { value = 1, tone = "muted", title = "Signed out: log in again in OMP" } }, max = 1 },
			})
		end
	end
	if left > 0 then
		table.insert(card, { id = "more", text = string.format("%d more %s", left, if left == 1 then "account" else "accounts"), tone = "muted" })
	end
end

local function weekRows(card: { WidgetCardRow }, groups: { any }, now: number)
	if not entries then
		table.insert(card, { id = "empty", text = if historyFailed then "OMP could not read the past week." else "Reading the past week…", tone = "muted" })
		return
	end
	local spends = spending(now)
	local today = midnightAfter(now) - DAY
	local days = {}
	for day = 1, 7 do
		days[day] = today - (7 - day) * DAY + 12 * HOUR
	end
	local axis = {}
	for day = 1, 7 do
		axis[day] = { value = 0, title = weekday(days[day]) }
	end
	table.insert(card, { id = "days", text = "", chart = { series = axis, max = 1 } })
	local unmatched = 0
	for _, group in groups do
		-- Accounts whose windows have different lengths are not one unit: a
		-- section per length.
		local lengths: { string } = {}
		local members: { [string]: { any } } = {}
		for _, lane in group.lanes do
			local spend = spends[lane.account.id]
			if not spend then
				unmatched += 1
				continue
			end
			if not members[spend.window] then
				members[spend.window] = {}
				table.insert(lengths, spend.window)
			end
			table.insert(members[spend.window], { account = lane.account, spend = spend })
		end
		for _, length in lengths do
			if #card >= MAX_CARD_ROWS - 4 then
				break
			end
			local list = members[length]
			local totals = table.create(7, 0)
			local peak, accountPeak, total = 0, 0, 0
			for _, member in list do
				local sum = 0
				for day, value in member.spend.days do
					totals[day] += value
					accountPeak = math.max(accountPeak, value)
					sum += value
				end
				member.sum = sum
				total += sum
			end
			for _, value in totals do
				peak = math.max(peak, value)
			end
			table.sort(list, function(a, b)
				return a.sum > b.sum
			end)
			local unit = if length == "7d" then "weekly" elseif length == "30d" then "monthly" else length
			table.insert(card, { id = "spent." .. group.provider.id .. length, heading = true, text = group.provider.name,
				label = string.format("%.1f %s quotas spent", total, unit) })
			local bars = {}
			for day = 1, 7 do
				local named = {}
				for _, member in list do
					if member.spend.days[day] >= 0.005 then
						table.insert(named, member.account.name .. " " .. share(member.spend.days[day]))
					end
				end
				local title = (if day == 7 then "Today" else weekday(days[day]) .. " " .. date(days[day]))
					.. ": " .. share(totals[day]) .. " of one " .. unit .. " quota"
				if #named > 0 then
					title ..= " (" .. table.concat(named, ", ") .. ")"
				end
				bars[day] = { value = totals[day], title = string.sub(title, 1, 200) }
			end
			table.insert(card, { id = "total." .. group.provider.id .. length, label = "All",
				text = "peak " .. share(peak), chart = { series = bars, max = math.max(peak, 0.01) } })
			for _, member in list do
				if #card >= MAX_CARD_ROWS - 2 then
					break
				end
				local spark = {}
				for day = 1, 7 do
					spark[day] = {
						value = member.spend.days[day],
						title = (if day == 7 then "Today" else weekday(days[day])) .. ": " .. share(member.spend.days[day]),
					}
				end
				table.insert(card, { id = "spark." .. hashed(member.account.id), label = member.account.name,
					text = share(member.sum), chart = { kind = "spark", series = spark, max = math.max(accountPeak, 0.01) } })
			end
		end
	end
	if unmatched > 0 then
		table.insert(card, { id = "unmatched", tone = "muted",
			text = string.format("No history for %d %s", unmatched, if unmatched == 1 then "account" else "accounts") })
	end
end

---- the bar ----------------------------------------------------------------

local function barView(lanes: { Lane }, card: { WidgetCardRow }, now: number): WidgetView
	local chosen: Lane? = nil
	local pinned = false
	if pinnedKey then
		for _, lane in lanes do
			if lane.account.key == pinnedKey then
				chosen, pinned = lane, true
			end
		end
		if not chosen then
			return { text = if rows then "Pinned account not found" else "Reading quota…", tone = "muted", card = card }
		end
	else
		-- Running dry or coming back changes what you can do; a routine reset does not.
		local rank = { dry = 1, back = 1, reset = 2, none = 3 }
		for _, lane in lanes do
			local best = chosen
			if not best or rank[lane.event.kind] < rank[best.event.kind]
				or (rank[lane.event.kind] == rank[best.event.kind] and lane.event.at < best.event.at)
			then
				chosen = lane
			end
		end
	end
	if not chosen then
		return { text = if rows then "No accounts" elseif failure then "Quota unavailable" else "Reading quota…", tone = "muted", card = card }
	end
	local words, tone = eventWords(chosen, now)
	local spends = spending(now)
	local recent = table.create(SAMPLES, 0)
	for account, spend in spends do
		if pinned and account ~= chosen.account.id then
			continue
		end
		for step, value in spend.recent do
			recent[step] += value
		end
	end
	local peak = 0
	for _, value in recent do
		peak = math.max(peak, value)
	end
	for step, value in recent do
		recent[step] = if peak > 0 then value / peak else 0
	end
	local icon: string? = nil
	for _, provider in PROVIDERS do
		if provider.id == chosen.account.provider then
			icon = provider.icon
		end
	end
	local stale = failure ~= nil and readAt ~= nil
	return {
		text = chosen.account.name .. " " .. words .. (if stale then " · " .. model.span(now - (readAt :: number)) .. " old" else ""),
		icon = icon,
		-- A spent account is old news in the bar; only what is about to stop is tinted.
		tone = if chosen.event.kind == "dry" or nearlySpent(chosen) then "warn" else nil,
		series = if entries then recent else nil,
		card = card,
	}
end

local function rebuild()
	targets = {}
	local now = os.time() * 1000
	local accounts = model.accounts(rows or {}, now)
	local lanes: { Lane } = {}
	for _, account in accounts do
		table.insert(lanes, laneOf(account, now))
	end
	table.sort(lanes, function(a, b)
		if a.event.at ~= b.event.at then
			return a.event.at < b.event.at
		end
		return a.account.name < b.account.name
	end)
	local groups = {}
	for _, provider in PROVIDERS do
		local group = { provider = provider, lanes = {} :: { Lane }, signedOut = {} :: { any } }
		for _, lane in lanes do
			if lane.account.provider == provider.id then
				table.insert(group.lanes, lane)
			end
		end
		for _, login in signedOut do
			if login.provider == provider.id then
				table.insert(group.signedOut, login)
			end
		end
		if #group.lanes > 0 or #group.signedOut > 0 then
			table.insert(groups, group)
		end
	end

	local card: { WidgetCardRow } = {}
	table.insert(card, { id = "tabs", tabs = true, actions = {
		{ id = "ahead", label = "Ahead", selected = tab == "ahead" },
		{ id = "week", label = "Past week", selected = tab == "week" },
	} })
	if failure then
		table.insert(card, { id = "failed", tone = "warn", text = failure })
		if readAt then
			table.insert(card, { id = "stale", tone = "warn", text = "Showing the reading from " .. model.span(now - readAt) .. " ago." })
		end
	end
	if not rows then
		if not failure then
			table.insert(card, { id = "empty", text = "Reading quota…", tone = "muted" })
		end
	elseif tab == "ahead" then
		aheadRows(card, groups, now)
	else
		weekRows(card, groups, now)
	end
	if rows and #card < MAX_CARD_ROWS then
		local pinned: model.Account? = nil
		for _, account in accounts do
			if pinnedKey and account.key == pinnedKey then
				pinned = account
			end
		end
		local oldest: number? = nil
		for _, account in accounts do
			if account.measuredAt and (not oldest or account.measuredAt < oldest) then
				oldest = account.measuredAt
			end
		end
		local age = if oldest then "Measured " .. model.span(now - oldest) .. " ago" else "Not measured"
		local foot: WidgetCardRow = { id = "foot", text = age,
			tone = if oldest and now - oldest >= STALE then "warn" else "muted" }
		if pinnedKey then
			foot.text = (if pinned then pinned.name else "A missing account") .. " is pinned · " .. age
			targets.foot = { act = "unpin", account = "", key = pinnedKey }
			foot.actions = { { id = "unpin", label = "Unpin" } }
		end
		table.insert(card, foot)
	end
	view = barView(lanes, card, now)
end

---- events -----------------------------------------------------------------

local function readPin(): boolean
	local ok, key = pcall(tern.kv.get, PIN_STORE_KEY)
	if not ok then
		tern.log.warn("Could not read the OMP quota pin.")
		return false
	end
	pinnedKey = if type(key) == "string" and #key == 64 and string.match(key, "^[0-9a-f]+$") then key else nil
	return true
end

local function onAction(event: WidgetActionEvent): boolean
	if event.widget ~= WIDGET_ID then
		return false
	end
	if event.row == "tabs" then
		if event.act ~= "ahead" and event.act ~= "week" then
			return false
		end
		tab = event.act
	else
		local target = targets[event.row]
		if not target or target.act ~= event.act then
			return false
		end
		if event.act == "open" then
			local id = target.key or target.account
			opened = if opened == id then nil else id
		else
			if not readPin() then
				return false
			end
			local key = if event.act == "pin" then target.key else nil
			-- If the persisted pin changed, don't clear another account's pin.
			if event.act == "pin" or target.key == pinnedKey then
				if not pcall(tern.kv.set, PIN_STORE_KEY, key) then
					tern.log.warn("Could not save the OMP quota pin.")
					return false
				end
				pinnedKey = key
			end
		end
	end
	rebuild()
	tern.chrome.refresh()
	return true
end

function widget.register()
	readPin()
	rebuild()
	tern.on("widget_action", onAction)
	tern.chrome.widget(WIDGET_ID, {
		name = "OMP Quota",
		description = "The next time an account runs dry or comes back; the card lays every account on one week",
		styles = { "text", "graph" },
		render = function()
			return view
		end,
	})
end

-- A failed fetch keeps the last reading and says how old it is.
function widget.update(reported: { any }?, reason: string?, reportedSignedOut: { any }?)
	if reported then
		rows = reported
		signedOut = reportedSignedOut or {}
		readAt = os.time() * 1000
		failure = nil
	else
		failure = reason or "OMP returned no usage."
	end
	readPin()
	rebuild()
end

function widget.history(reported: { any }?)
	if reported then
		entries = reported
	end
	historyFailed = reported == nil
	rebuild()
end

return widget
