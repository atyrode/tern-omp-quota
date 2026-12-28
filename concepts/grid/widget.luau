--!strict
-- A matrix: one line per account, one column per window. Every card row is one
-- cell, and card.css places it in its column by the start of its `data-id`.
local model = require('./model')

local widget = {}

local WIDGET_ID = "usage"
local PIN_STORE_KEY = "pinnedAccount"
local MAX_CARD_ROWS = 32
local DAY = 86400000
-- A reading this much older than now is called out on its account.
local OLD_MS = 600000

local PROVIDERS = {
	{ id = "anthropic", name = "Anthropic", icon = "provider-anthropic" },
	{ id = "openai-codex", name = "OpenAI", icon = "provider-openai-codex" },
}

-- The columns after the name: short window, long window, model family.
local SHORT, LONG, TIER = 1, 2, 3
local COLUMN_FLAGS = { "5", "l", "f" }

type Cells = { [number]: model.Window }
type Entry = {
	account: model.Account,
	cells: Cells,
	cut: { [number]: boolean },
}
type ActionTarget = { key: string, act: string }

local rows: { any }? = nil
local signedOut: { any } = {}
local failure: string? = nil
local readAt: number? = nil
local pinnedKey: string? = nil
local view: WidgetView = { text = "Reading quota…", tone = "overview" }
local actionTargets: { [string]: ActionTarget } = {}
local actionSalt = tostring(tern.now()) .. ":" .. tostring(math.random())

local function readPin(): boolean
	local ok, key = pcall(tern.kv.get, PIN_STORE_KEY)
	if not ok then
		tern.log.warn("Could not read the OMP quota pin.")
		return false
	end
	pinnedKey = if type(key) == "string" and #key == 64 and string.match(key, "^[0-9a-f]+$") then key else nil
	return true
end

-- Keeps durable identities out of card events and guards against stale clicks
-- after account ordering changes.
local function pinAction(row: WidgetCardRow, prefix: string, key: string)
	local isPinned = key == pinnedKey
	local act = if isPinned then "unpin" else "pin"
	local id = prefix .. string.sub(tern.sha256(actionSalt .. ":" .. key), 1, 24)
	row.id = id
	row.actions = { { id = act, label = if isPinned then "Pinned" else "Pin", selected = isPinned } }
	actionTargets[id] = { key = key, act = act }
end

local function column(window: model.Window): number
	return if window.tiered then TIER elseif window.spanMs and window.spanMs < DAY then SHORT else LONG
end

-- The window each column shows: the one that stops the account first.
local function cellsOf(account: model.Account): Cells
	local cells: Cells = {}
	for _, window in account.windows do
		if window.used then
			local at = column(window)
			local held = cells[at]
			if not held or window == account.binding
				or (held ~= account.binding and (window.used :: number) > (held.used :: number))
			then
				cells[at] = window
			end
		end
	end
	return cells
end

local function countdown(window: model.Window, now: number): string
	local resetsAt = window.resetsAt
	if window.runsOutAt then
		return "dry in " .. model.span(window.runsOutAt - now)
	elseif not resetsAt then
		return if window.level == "error" then "spent" else "no reset"
	elseif resetsAt <= now then
		return "reset due"
	end
	local left = model.span(resetsAt - now)
	return if window.level == "error" then "back " .. left else left
end

local function cellRow(window: model.Window, at: number, binding: boolean, now: number): WidgetCardRow
	local used = window.used :: number
	local tone = if window.level == "error" then "error" elseif window.level == "warn" then "warn" else nil
	local usage = model.percent(used)
	local marks = nil
	if window.elapsed then
		marks = { { value = window.elapsed, title = model.percent(window.elapsed) .. " of the window has passed" } }
	end
	return {
		id = "c" .. at .. (if binding then "-bind" else "") .. (if tone then "-" .. tone else "") .. (if used <= 0 then "-zero" else ""),
		label = usage,
		text = countdown(window, now),
		tone = tone,
		chart = {
			series = { { value = used, title = window.name .. ": " .. usage .. " used", tone = tone } },
			marks = marks,
			min = 0,
			max = 1,
		},
	}
end

local function resetCount(count: number): string
	return string.format("%d %s", count, if count == 1 then "reset" else "resets")
end

-- The quiet second line under a name: what the cells do not already say.
local function note(account: model.Account, now: number): string?
	-- Beside the Pinned button there is room for one short thing.
	if account.key ~= nil and account.key == pinnedKey and account.resets > 0 then
		return resetCount(account.resets)
	end
	local parts: { string } = {}
	local binding = account.binding
	if account.state == "spent" then
		table.insert(parts, "Spent")
	elseif account.state == "low" and binding and not binding.runsOutAt then
		table.insert(parts, "Low")
	elseif account.state == "unknown" then
		table.insert(parts, "No reading")
	end
	local measured = account.measuredAt
	if measured and now - measured >= OLD_MS then
		table.insert(parts, model.span(now - measured) .. " old")
	end
	if account.resets > 0 then
		table.insert(parts, resetCount(account.resets) .. (if #parts == 0 then " saved" else ""))
	end
	return if #parts > 0 then table.concat(parts, " · ") else nil
end

local function nameRows(entry: Entry, now: number): WidgetCardRow
	local account = entry.account
	local flags = "n-"
	for at = SHORT, TIER do
		if entry.cut[at] then
			flags ..= "cut" .. COLUMN_FLAGS[at] .. "-"
		elseif not entry.cells[at] then
			flags ..= "no" .. COLUMN_FLAGS[at] .. "-"
		end
	end
	local quiet = note(account, now)
	local row: WidgetCardRow = {
		id = flags,
		text = account.name,
		-- Never absent: card.css hangs the long window's empty cell from it.
		label = quiet or " ",
		tone = if account.state == "spent" then "error" else nil,
	}
	if account.key then
		pinAction(row, flags, account.key)
	end
	return row
end

-- How much of the provider's long windows is left, in whole windows.
local function room(entries: { Entry }): (string?, number, number, string)
	local left, count = 0, 0
	local shared: string? = nil
	for _, entry in entries do
		local window = entry.cells[LONG]
		if window then
			count += 1
			left += 1 - (window.used :: number)
			shared = if shared == nil or shared == window.name then window.name else "mix"
		end
	end
	if count == 0 then
		return nil, 0, 0, "mix"
	end
	local tenths = math.round(left * 10)
	local amount = if tenths == 0 and left > 0 then "<0.1"
		elseif tenths % 10 == 0 then string.format("%d", tenths / 10)
		else string.format("%.1f", tenths / 10)
	local unit = if shared == "7d" then "week" elseif shared == "30d" then "month" else "account"
	if count > 1 then
		unit ..= "s"
	end
	return string.format("%s of %d %s left", amount, count, unit), tonumber(amount) or left, count, shared or "mix"
end

local function signedOutText(provider: string): string?
	local names: { string } = {}
	local unnamed = 0
	for _, credential in signedOut do
		if credential.provider == provider then
			local email: string? = credential.email
			if email then
				table.insert(names, string.match(email, "^[^@]+") or email)
			else
				unnamed += 1
			end
		end
	end
	if unnamed > 0 then
		table.insert(names, string.format("%d unnamed", unnamed))
	end
	if #names == 0 then
		return nil
	end
	local text = "Signed out: " .. table.concat(names, ", ")
	return if #text <= 200 then text else string.sub(text, 1, 197) .. "…"
end

-- Calm cells go first, family and short windows before long ones, emptiest
-- first; then any cell that is not the one that binds. Returns how many were left out.
local function cutCells(entries: { Entry }, excess: number): number
	local candidates: { { entry: Entry, at: number, rank: number } } = {}
	for _, entry in entries do
		for at = SHORT, TIER do
			local window = entry.cells[at]
			if window and window ~= entry.account.binding then
				-- The long window is what the heading totals: it goes last.
				local rank = (if window.level == "ok" then 0 else 4) + (if at == LONG then 2 else 0)
					+ (window.used :: number)
				table.insert(candidates, { entry = entry, at = at, rank = rank })
			end
		end
	end
	table.sort(candidates, function(a, b)
		return a.rank < b.rank
	end)
	local cut = math.min(excess, #candidates)
	for index = 1, cut do
		local candidate = candidates[index]
		candidate.entry.cells[candidate.at] = nil
		candidate.entry.cut[candidate.at] = true
	end
	return cut
end

local function cellCount(entry: Entry): number
	local count = 0
	for at = SHORT, TIER do
		if entry.cells[at] then
			count += 1
		end
	end
	return count
end

local function footer(accounts: { model.Account }, now: number): { WidgetCardRow }
	local result: { WidgetCardRow } = {}
	local measured: number? = nil
	local lapses: number? = nil
	for _, account in accounts do
		if account.measuredAt then
			measured = math.max(measured or 0, account.measuredAt)
		end
		for _, expiry in account.resetExpiries do
			if expiry > now and (not lapses or expiry < lapses) then
				lapses = expiry
			end
		end
	end
	local taken = measured or readAt
	local age = if taken then model.span(math.max(0, now - taken)) .. " ago" else "never"
	local expiry = if lapses then "A saved reset lapses in " .. model.span(lapses - now) else nil
	table.insert(result, {
		id = if failure then "f-failed" else "f",
		heading = true,
		text = if failure then "Refresh failed · updated " .. age else "Updated " .. age,
		tone = if failure then "warn" else nil,
		label = expiry,
	})
	if failure then
		table.insert(result, { id = "why", text = failure, tone = "warn" })
	end
	table.insert(result, { id = "legend", text = "Countdowns are to the reset · the tick is time passed", tone = "muted" })
	return result
end

local function cardRows(accounts: { model.Account }, now: number): ({ WidgetCardRow }, { [string]: string })
	local groups: { [string]: { Entry } } = {}
	for _, account in accounts do
		local group = groups[account.provider]
		if not group then
			group = {}
			groups[account.provider] = group
		end
		table.insert(group, { account = account, cells = cellsOf(account), cut = {} })
	end

	-- Totals count every account, whether or not its cells end up shown.
	local totals: { [string]: { text: string?, left: number, count: number, long: string } } = {}
	local summary: { [string]: string } = {}
	local entries: { Entry } = {}
	for _, provider in PROVIDERS do
		local group = groups[provider.id] or {}
		local text, left, count, long = room(group)
		totals[provider.id] = { text = text, left = left, count = count, long = long }
		if text then
			summary[provider.id] = string.match(text, "^(.- of %d+)") :: string
		end
		table.move(group, 1, #group, #entries + 1, entries)
	end

	local foot = footer(accounts, now)
	local pinned = pinnedKey
	local pinnedEntry: Entry? = nil
	local needed = #foot
	for _, provider in PROVIDERS do
		if groups[provider.id] then
			needed += 1
		end
		if signedOutText(provider.id) then
			needed += 1
			if not groups[provider.id] then
				needed += 1
			end
		end
	end
	for _, entry in entries do
		needed += 1 + cellCount(entry)
		if pinned and entry.account.key == pinned then
			pinnedEntry = entry
		end
	end
	if pinned and not pinnedEntry then
		needed += 1
	end

	local cut, hidden = 0, 0
	if needed > MAX_CARD_ROWS then
		-- One row goes to the line that says what was left out.
		needed += 1
		cut = cutCells(entries, needed - MAX_CARD_ROWS)
		needed -= cut
	end
	local dropped: { [Entry]: boolean } = {}
	for index = #entries, 1, -1 do
		if needed <= MAX_CARD_ROWS then
			break
		end
		local entry = entries[index]
		if entry ~= pinnedEntry then
			dropped[entry] = true
			hidden += 1
			needed -= 1 + cellCount(entry)
		end
	end

	local card: { WidgetCardRow } = {}
	for _, provider in PROVIDERS do
		local group = groups[provider.id]
		local out = signedOutText(provider.id)
		if not group and not out then
			continue
		end
		local total = totals[provider.id]
		local long = if total then total.long else "mix"
		table.insert(card, {
			id = "h-" .. provider.id .. "-l" .. long,
			heading = true,
			text = provider.name,
			label = if total then total.text else nil,
		})
		for _, entry in group or {} do
			if dropped[entry] then
				continue
			end
			table.insert(card, nameRows(entry, now))
			for at = SHORT, TIER do
				local window = entry.cells[at]
				if window then
					table.insert(card, cellRow(window, at, window == entry.account.binding, now))
				end
			end
		end
		if out then
			table.insert(card, { id = "out", text = out, tone = "warn" })
		end
	end

	if cut > 0 or hidden > 0 then
		local parts: { string } = {}
		if cut > 0 then
			table.insert(parts, string.format("%d calmer %s (…)", cut, if cut == 1 then "reading" else "readings"))
		end
		if hidden > 0 then
			table.insert(parts, string.format("%d %s", hidden, if hidden == 1 then "account" else "accounts"))
		end
		table.insert(card, { id = "cut", text = "Left out to fit: " .. table.concat(parts, " and "), tone = "muted" })
	end
	if pinned and not pinnedEntry then
		local row: WidgetCardRow = { text = "Pinned account has no reading", tone = "muted" }
		pinAction(row, "gone-", pinned)
		table.insert(card, row)
	end
	table.move(foot, 1, #foot, #card + 1, card)
	return card, summary
end

local function pinnedView(account: model.Account, now: number, card: { WidgetCardRow }): WidgetView
	local parts: { string } = { account.name }
	local cells = cellsOf(account)
	local tone: string? = nil
	for at = SHORT, TIER do
		local window = cells[at]
		if window then
			local text = window.name .. " " .. model.percent(window.used :: number)
			if window.level == "error" or window.runsOutAt then
				text ..= " " .. countdown(window, now)
			end
			table.insert(parts, text)
			if window == account.binding and window.level ~= "ok" then
				tone = window.level
			end
		end
	end
	if #parts == 1 then
		table.insert(parts, "no reading")
	end
	if failure then
		table.insert(parts, "old reading")
	end
	local icon: string? = nil
	for _, provider in PROVIDERS do
		if provider.id == account.provider then
			icon = provider.icon
		end
	end
	local binding = account.binding
	return {
		text = table.concat(parts, "  ·  "),
		icon = icon,
		value = if binding then binding.used else nil,
		tone = "pinned" .. (if tone then "-" .. tone else ""),
		card = card,
	}
end

function widget.rebuild()
	actionTargets = {}
	local now = os.time() * 1000
	local reported = rows
	if not reported then
		local text = failure or "Reading OMP usage…"
		view = {
			text = if failure then "Quota unavailable" else "Reading quota…",
			tone = "overview",
			card = { { text = text, tone = if failure then "warn" else "muted" } },
		}
		return
	end

	local accounts = model.accounts(reported, now)
	local card, summary = cardRows(accounts, now)
	if pinnedKey then
		for _, account in accounts do
			if account.key == pinnedKey then
				view = pinnedView(account, now, card)
				return
			end
		end
		view = { text = "Pinned account has no reading", tone = "overview", card = card }
		return
	end

	local parts: { string } = {}
	for _, provider in PROVIDERS do
		local left = summary[provider.id]
		if left then
			table.insert(parts, provider.name .. " " .. left)
		end
	end
	local text = if #parts > 0 then table.concat(parts, "  ·  ") .. " left" else "No quota reading"
	view = {
		text = if failure then text .. " (old reading)" else text,
		tone = "overview",
		card = card,
	}
end

local function onAction(event: WidgetActionEvent): boolean
	if event.widget ~= WIDGET_ID then
		return false
	end
	local target = actionTargets[event.row]
	if not target or target.act ~= event.act or not readPin() then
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
	widget.rebuild()
	tern.chrome.refresh()
	return true
end

function widget.register()
	readPin()
	widget.rebuild()
	tern.on("widget_action", onAction)
	tern.chrome.widget(WIDGET_ID, {
		name = "OMP Quota",
		description = "Room left per provider, or the pinned account's windows",
		styles = { "bar", "text" },
		render = function()
			return view
		end,
	})
end

function widget.update(reported: { any }?, reason: string?, out: { any }?)
	if reported then
		rows = reported
		signedOut = out or {}
		failure = nil
		readAt = os.time() * 1000
	else
		failure = reason or "OMP usage failed."
	end
	readPin()
	widget.rebuild()
end

return widget
