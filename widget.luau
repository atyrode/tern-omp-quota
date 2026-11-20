--!strict
local widget = {}

local WIDGET_ID = "usage"
local PIN_STORE_KEY = "pinnedAccount"

local PROVIDERS: { [string]: { full: string, icon: string } } = {
	anthropic = { full = "Anthropic", icon = "provider-anthropic" },
	["openai-codex"] = { full = "OpenAI", icon = "provider-openai-codex" },
}
local WEEKLY_WINDOW_NAMES: { [string]: string } = {
	["7 days"] = "7d",
	["Claude 7 Day"] = "7d",
	["Claude 7 Day (Fable)"] = "7d Fa.",
}
local MAX_CARD_ROWS = 32
local ACCOUNT_PREFIX = " • "
-- Usable monospace cells in a detail row after CSS padding.
local CARD_CELLS = 46
local MAX_CARD_TEXT_BYTES = 200

type QuotaRow = {
	provider: string,
	account: number,
	accountEmail: string?,
	accountKey: string?,
	label: string,
	used: number?,
	resetsAt: number?,
	credits: number?,
	creditExpiries: { number }?,
	status: string?,
}

type ProviderSummary = {
	count: number,
	used: number,
}
type ActionTarget = { key: string, act: string }

local rows: { QuotaRow }? = nil
local loading = true
local pinnedKey: string? = nil
local view: WidgetView = { text = "OMP quotas loading…", tone = "overview" }
local actionTargets: { [string]: ActionTarget } = {}
local actionSalt = tostring(tern.now()) .. ":" .. tostring(math.random())

local function windowName(label: string): string?
	return if label == "5 hours" then "5h" else WEEKLY_WINDOW_NAMES[label]
end

local function remainingPercent(summary: ProviderSummary?): string
	if not summary then
		return "—"
	end
	return string.format("%d%%", math.round((1 - summary.used / summary.count) * 100))
end

local function percent(used: number): string
	local rounded = math.round(used * 100)
	if rounded == 100 and used < 1 then
		return "<100%"
	end
	return string.format("%d%%", rounded)
end

local function tone(row: QuotaRow, used: number): string?
	if row.status == "exhausted" or used >= 1 then
		return "error"
	elseif used >= 0.9 or row.status == "warning" then
		return "warn"
	end
	return nil
end

local function remainingText(timestamp: number, now: number): string
	local remaining = timestamp - now
	if remaining <= 0 then
		return "passed"
	end
	local minutes = math.floor(remaining / 60000)
	if minutes >= 1440 then
		local days = math.floor(minutes / 1440)
		local hours = math.floor(minutes / 60) % 24
		return if hours == 0 then string.format("%dd", days) else string.format("%dd%dh", days, hours)
	elseif minutes >= 60 then
		local hours, rest = math.floor(minutes / 60), minutes % 60
		return if rest == 0 then string.format("%dh", hours) else string.format("%dh%02dm", hours, rest)
	elseif minutes >= 1 then
		return string.format("%dm", minutes)
	end
	return "<1m"
end

local function alignRight(text: string, width: number): string
	return string.rep(" ", math.max(0, width - (utf8.len(text) or #text))) .. text
end

local function windowText(row: QuotaRow, used: number, now: number, width: number): string
	-- A partial block leaves the rest of its cell blank before the track.
	local filled = if used >= 1 then width else math.min(width - 1, math.round(used * width))
	local meter = string.rep("█", filled) .. string.rep("░", width - filled)
	local reset = if row.resetsAt then remainingText(row.resetsAt, now) else "—"
	local usage = percent(used)
	-- Pad after the percentage so single-digit readings don't drift away from the bar.
	return meter .. "  " .. usage .. string.rep(" ", math.max(0, 5 - #usage)) .. " ↻ " .. alignRight(reset, 6)
end

local function pinnedView(provider: string?, tightest: QuotaRow?, now: number, card: { WidgetCardRow }): WidgetView
	local info = if provider then PROVIDERS[provider] else nil
	local used = if tightest then tightest.used else nil
	if not tightest or not used or not info then
		local label = if info then info.full else "Pinned account"
		return { text = label .. " · unavailable", tone = "muted", card = card }
	end
	local tag = windowName(tightest.label) or tightest.label
	local reset = if tightest.resetsAt then remainingText(tightest.resetsAt, now) else "—"
	local usage = percent(used)
	local severity = tone(tightest, used)
	return {
		text = string.format("%s  %s  %s", tag, usage, reset),
		icon = info.icon,
		title = string.format("%s · %s · %s used · reset: %s", info.full, tag, usage, reset),
		value = used,
		tone = "pinned-" .. tightest.provider .. (if severity then "-" .. severity else ""),
		card = card,
	}
end

local function readPin(): boolean
	local ok, key = pcall(tern.kv.get, PIN_STORE_KEY)
	if not ok then
		tern.log.warn("Could not read the OMP quota pin.")
		return false
	end
	pinnedKey = if type(key) == "string" and #key == 64 and string.match(key, "^[0-9a-f]+$") then key else nil
	return true
end

local function addAction(heading: WidgetCardRow, key: string, isPinned: boolean)
	-- Keep durable identities out of card events and guard against stale clicks
	-- after account ordering changes.
	local id = tern.sha256(actionSalt .. ":" .. key)
	local act = if isPinned then "unpin" else "pin"
	heading.id = id
	heading.actions = { { id = act, label = if isPinned then "Unpin" else "Pin" } }
	actionTargets[id] = { key = key, act = act }
end

local function rebuildViews(reportedRows: { QuotaRow })
	actionTargets = {}
	local summaries: { [string]: ProviderSummary } = {}
	local order: { number } = table.create(#reportedRows)
	local tagWidth = 0
	for index, row in reportedRows do
		if PROVIDERS[row.provider] then
			table.insert(order, index)
			local tag = windowName(row.label) or row.label
			tagWidth = math.max(tagWidth, utf8.len(tag) or #tag)
			local used = row.used
			if not pinnedKey and used and WEEKLY_WINDOW_NAMES[row.label] == "7d"
				and row.status ~= "unknown" and row.status ~= "disabled"
			then
				local summary = summaries[row.provider]
				if summary then
					summary.count += 1
					summary.used += used
				else
					summaries[row.provider] = { count = 1, used = used }
				end
			end
		end
	end
	-- Percent and reset columns take 16 cells including the two-cell gap after the bar.
	local meterWidth = math.max(1, CARD_CELLS - tagWidth - 16 - 2)
	table.sort(order, function(i, j)
		local a, b = reportedRows[i], reportedRows[j]
		if a.provider ~= b.provider then
			return a.provider < b.provider
		elseif a.account ~= b.account then
			return a.account < b.account
		end
		return i < j
	end)

	local card: { WidgetCardRow } = table.create(math.min(#order, MAX_CARD_ROWS))
	local count = 0
	local maxRows = if pinnedKey then MAX_CARD_ROWS - 1 else MAX_CARD_ROWS
	local function addRow(text: string, label: string?, rowTone: string?)
		count += 1
		if count <= maxRows then
			card[count] = { text = text, label = label, tone = rowTone }
		end
	end

	local now = os.time() * 1000
	local hasPinnedHeading = false
	local pinnedProvider: string? = nil
	local pinnedTightest: QuotaRow? = nil
	local previousProvider: string? = nil
	local omittedAccounts = 0
	local position = 1
	while position <= #order do
		local firstPosition = position
		local first = reportedRows[order[position]]
		local key = first.accountKey
		local isPinned = key ~= nil and key == pinnedKey
		local tightest: QuotaRow? = nil
		local highest = -1
		repeat
			local row = reportedRows[order[position]]
			local used = row.used
			if isPinned and used and row.status ~= "unknown"
				and (used > highest
					or (used == highest and row.status == "exhausted" and tightest and tightest.status ~= "exhausted"))
			then
				tightest = row
				highest = used
			end
			position += 1
			local nextRow = if position <= #order then reportedRows[order[position]] else nil
			if not nextRow or nextRow.provider ~= first.provider or nextRow.account ~= first.account then
				break
			end
		until false

		if isPinned then
			pinnedProvider = first.provider
			pinnedTightest = tightest
		end

		if omittedAccounts > 0 then
			omittedAccounts += 1
			continue
		end

		local previousCount = count
		if first.provider ~= previousProvider then
			-- The stylesheet uses the unlabeled accent heading for the provider divider.
			addRow(PROVIDERS[first.provider].full, nil, if first.provider == "anthropic" then "warn" else "accent")
			previousProvider = first.provider
		end
		local email = first.accountEmail
		local accountHeading = if email and email ~= "" and #email <= MAX_CARD_TEXT_BYTES - #ACCOUNT_PREFIX then email
			else string.format("Account %d", first.account)
		addRow(ACCOUNT_PREFIX .. accountHeading, nil, nil)
		local heading = card[count]

		local credits: number? = nil
		local expiries: { number }? = nil
		for windowPosition = firstPosition, position - 1 do
			local row = reportedRows[order[windowPosition]]
			local used = row.used
			if row.label == "" then
				addRow("Quota unavailable", nil, "muted")
			else
				local label = windowName(row.label) or row.label
				if used then
					local rowTone = tone(row, used) or (if row.status == "unknown" then "muted" else "ok")
					addRow(windowText(row, used, now, meterWidth), label, rowTone)
				else
					addRow("Unavailable", label, "muted")
				end
			end
			credits = row.credits or credits
			expiries = row.creditExpiries or expiries
		end

		if credits and credits > 0 then
			local text = "—"
			if expiries and #expiries > 0 then
				local dates = table.create(#expiries)
				for _, expiresAt in expiries do
					table.insert(dates, string.format("%dd", math.max(0, math.ceil((expiresAt - now) / 86400000))))
				end
				text = table.concat(dates, ", ")
			end
			local label = string.format("%d %s", credits, if credits == 1 then "reset" else "resets")
			addRow(if #text <= MAX_CARD_TEXT_BYTES then text else string.sub(text, 1, MAX_CARD_TEXT_BYTES - 3) .. "…", label, "muted")
		end

		-- Keep account groups intact and reserve a row for overflow if more follow.
		local capacity = if position <= #order then maxRows - 1 else maxRows
		if count > capacity then
			for index = math.min(count, maxRows), previousCount + 1, -1 do
				table.remove(card, index)
			end
			count = previousCount
			omittedAccounts = 1
		elseif key and heading then
			addAction(heading, key, isPinned)
			if isPinned then
				hasPinnedHeading = true
				maxRows = MAX_CARD_ROWS
			end
		end
	end

	if omittedAccounts > 0 then
		local noun = if omittedAccounts == 1 then "account" else "accounts"
		addRow(string.format("%d more %s", omittedAccounts, noun), nil, "muted")
	end
	if #order == 0 then
		addRow(if loading then "Loading OMP quota data…" else "No OMP quota data", nil, "muted")
	end
	local pin = pinnedKey
	if pin and not hasPinnedHeading then
		local heading: WidgetCardRow = {
			text = if pinnedProvider then "Pinned account"
				elseif loading then "Loading pinned account…"
				else "Pinned account quota unavailable",
			tone = "muted",
		}
		addAction(heading, pin, true)
		table.insert(card, 1, heading)
	end

	if pin then
		view = if loading then { text = "Pinned account loading…", tone = "muted", card = card }
			else pinnedView(pinnedProvider, pinnedTightest, now, card)
	elseif loading then
		view = { text = "OMP quotas loading…", tone = "overview", card = card }
	else
		local anth = remainingPercent(summaries.anthropic)
		local oai = remainingPercent(summaries["openai-codex"])
		view = { text = string.format("7d 🟠 Anth. %s 🔵 OAI. %s", anth, oai), tone = "overview", card = card }
	end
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
	rebuildViews(rows or {})
	tern.chrome.refresh()
	return true
end

function widget.register()
	readPin()
	rebuildViews(rows or {})
	tern.on("widget_action", onAction)
	tern.chrome.widget(WIDGET_ID, {
		name = "OMP Quota",
		description = "Average 7-day quota remaining by provider, or usage and reset time for the tightest pinned quota window",
		styles = { "bar", "text" },
		render = function()
			return view
		end,
	})
end

function widget.update(reportedRows: { QuotaRow }?)
	rows = reportedRows
	loading = false
	readPin()
	rebuildViews(reportedRows or {})
end

return widget
