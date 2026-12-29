--!strict
-- How much of each account's quota is used, one line per account by its weekly
-- or monthly limit, the emptiest first, with the 5h limit as a second mark. Meant
-- to be read in a second, many times a day: only what OMP and Antigravity report.
local quota = require('./quota')
local model = require('./model')

local widget = {}

local WIDGET_ID = "usage"
-- Tern drops rows past this.
local MAX_CARD_ROWS = 32
-- The card folds accounts into counted lines to stay about this tall (px).
local MAX_CARD_HEIGHT = 640
local CONFIRM_MS = 15000
-- "Use it" can land where "Use reset" was: a double click must not reach it.
local SETTLE_MS = 700
local MAX_RESET_ROWS = 4
local MAX_TEXT = 200
-- How long the card says why a switch did not work.
local NOTICE_MS = 30000

local PROVIDERS: { [string]: string } = {
	anthropic = "Anthropic",
	["openai-codex"] = "OpenAI",
	["google-ai-ultra"] = "Google AI Ultra",
	antigravity = "Antigravity",
}
-- Those that give saved resets.
local RESETTABLE: { [string]: boolean } = { anthropic = true, ["openai-codex"] = true }
-- Window names the stylesheet draws in their own column, from the row id.
local STYLED_WINDOWS: { [string]: boolean } = { ["5h"] = true, ["7d"] = true, ["30d"] = true, ["1mo"] = true, Fable = true }

type Account = model.Account
type Window = model.Window
type SavedReset = model.SavedReset
type Button = { id: string, label: string, selected: boolean? }
-- What a row's button does, kept here so no durable id reaches the card.
type Action = { account: string, target: string?, credit: string?, pause: boolean? }
type Spend = { target: string, credit: string }
type Ask = { target: string, credit: string, row: string, at: number, shownAt: number }
type Result = { outcome: quota.Outcome, reason: string?, account: string, clears: string, target: string, credit: string }
-- One account's lines on the card, and their height in px.
type Block = { account: Account, rows: { WidgetCardRow }, height: number, hidden: boolean, group: number }

local rows: { any }? = nil
-- Why the latest reading failed, while the last good one stays up.
local failure: string? = nil
local readAt: number? = nil

-- The account whose details are unfolded; not kept across restarts.
local openId: string? = nil
local asking: Ask? = nil
local busy: Spend? = nil
local results: { [string]: Result } = {}
-- Resets tried since the last good reading, which may still offer them.
local unread: { [string]: boolean } = {}
-- Accounts just switched, by identity, until OMP has been told.
local switching: { [string]: boolean } = {}
local telling = false
-- Why a switch did not work, for a moment.
local notice: { text: string, at: number }? = nil
local refreshNow: () -> () = function() end
-- The login the chat on screen uses, if any.
local followed: { provider: string, credentialId: number }? = nil

local view: WidgetView = { text = "Reading quota…", tone = "muted" }
local targets: { [string]: { [string]: Action } } = {}
local salt = tostring(tern.now()) .. ":" .. tostring(math.random())

local function clip(text: string): string
	return if #text <= MAX_TEXT then text else string.sub(text, 1, MAX_TEXT - 3) .. "…"
end

local function hashed(text: string): string
	return string.sub(tern.sha256(salt .. ":" .. text), 1, 16)
end

local function spendKey(target: string, credit: string): string
	return target .. "\0" .. credit
end

local function plural(count: number, one: string, many: string): string
	return `{count} {if count == 1 then one else many}`
end

local function list(words: { string }): string
	if #words < 2 then
		return words[1] or ""
	end
	return table.concat(words, ", ", 1, #words - 1) .. " and " .. words[#words]
end

local function identity(account: Account): string
	return account.key or account.id
end

---- words about time -------------------------------------------------------

-- When it starts over: the one time OMP reports.
local function timePhrase(window: Window, now: number): string
	local resetsAt = window.resetsAt
	if window.level == "unknown" then
		return "no reading"
	elseif not resetsAt then
		return if window.level == "error" then "used up" else "no reset time"
	elseif resetsAt <= now then
		return "reset due"
	end
	return (if window.level == "error" then "back in " else "resets in ") .. model.span(resetsAt - now)
end

local function rowTone(window: Window): string?
	return if window.level == "error" then "error"
		elseif window.level == "warn" then "warn"
		elseif window.level == "unknown" then "muted"
		else nil
end

---- account rows -----------------------------------------------------------

-- A row's second drawing, from one chart: its bar is the 5h limit's slim bar, its
-- mark the pie that fills as `timed` nears its reset. A second mark, told apart by
-- its tone, is the sign that `warning` explains.
local function marks(short: Window?, timed: Window?, now: number, warning: string?): WidgetCardChart?
	local pie: { WidgetCardBar }? = nil
	if timed and timed.resetsAt and timed.spanMs then
		local passed = math.clamp(1 - (timed.resetsAt - now) / timed.spanMs, 0, 1)
		pie = { { value = passed, title = `{model.percent(passed)} of the {timed.name} window has passed` } }
		if warning then
			table.insert(pie, { value = 0, title = warning, tone = "accent" })
		end
	end
	local used = if short then short.used else nil
	if not pie and not used then
		return nil
	end
	return {
		-- A chart needs a bar: without a 5h limit the stylesheet hides it.
		series = { if short and used
			then { value = used, tone = rowTone(short), title = `{short.name}: {model.percent(used)} used` }
			else { value = 0 } },
		marks = pie,
		max = 1,
	}
end

-- Why quota is about to go to waste, or nil.
local function unusedWords(account: Account, now: number): string?
	local main = account.main
	if not account.unused or not main or not main.resetsAt then
		return nil
	end
	local period = if main.name == "7d" then "week's"
		elseif main.name == "30d" or main.name == "1mo" then "month's"
		else main.name
	return `{model.percent(account.unused)} of this {period} quota is unused and is lost in {model.span(main.resetsAt - now)}`
end

-- The window's part of a row id, and the row's label: a name the stylesheet
-- does not know goes in front of the percentage.
local function windowParts(window: Window): (string, string)
	local used = if window.used and window.level ~= "unknown" then model.percent(window.used) else "—"
	if STYLED_WINDOWS[window.name] then
		return string.lower(window.name), used
	end
	return "other", clip(window.name .. " " .. used)
end

-- What a saved reset clears, in the windows' names. The model leaves a limit
-- the account does not report today as its id ("anthropic:5h").
local function clearsWords(saved: SavedReset): string
	local names: { string } = {}
	for _, limit in saved.clears or {} do
		local name: string? = if not string.find(limit, ":", 1, true) then limit else nil
		if not name then
			local tier = string.match(limit, "^[%w%-]+:%d+[hd]:(%a+)$")
			name = if tier
				then string.upper(string.sub(tier, 1, 1)) .. string.sub(tier, 2)
				else string.match(limit, "^[%w%-]+:(%d+[hd])$")
		end
		if not name then
			return "its limits"
		elseif not table.find(names, name) then
			table.insert(names, name)
		end
	end
	return if #names == 0 then "its limits" else list(names)
end

local function spendable(account: Account, saved: SavedReset, now: number): boolean
	return saved.usable and not saved.settling and account.resetTarget ~= nil
		and (not saved.expiresAt or saved.expiresAt > now)
end

local MAYBE_USED = "This reset may have been used. Waiting for a newer reading."

local function usedWords(result: Result): string
	return `Reset used: it cleared {result.clears}`
end

local function refusedWords(result: Result): string
	return `Reset not used: {result.reason or "it is still there"}`
end

type Entry = { row: WidgetCardRow, actions: { { button: Button, action: Action } }?, height: number }

local function resetEntry(account: Account, saved: SavedReset, now: number): Entry
	local target = account.resetTarget
	local key = spendKey(target or account.id, saved.id)
	local id = "r-" .. hashed(key)
	local clears = clearsWords(saved)
	local who: Action = { account = account.id, target = target, credit = saved.id }
	local result = results[key]

	if busy and spendKey(busy.target, busy.credit) == key then
		return { row = { id = id .. "-busy", text = "Using reset…" }, height = 24 }
	elseif asking and spendKey(asking.target, asking.credit) == key then
		return {
			row = { id = asking.row, text = clip(`Clears {clears}. This cannot be undone.`), tone = "warn" },
			actions = {
				{ button = { id = "use", label = "Use it" }, action = who },
				{ button = { id = "cancel", label = "Cancel" }, action = who },
			},
			-- Counted as one line, so that asking never folds an account away.
			height = 24,
		}
	elseif result and result.outcome == "spent" then
		return { row = { id = id .. "-done", text = usedWords(result) }, height = 24 }
	elseif saved.settling or unread[key] then
		return {
			row = { id = id .. "-done", text = MAYBE_USED, tone = "warn" },
			height = 24,
		}
	end

	local offer: { { button: Button, action: Action } }? = nil
	if busy == nil and spendable(account, saved, now) then
		offer = { { button = { id = "ask", label = "Use reset" }, action = who } }
	end
	-- A later reading that still offers an unconfirmed reset settles it.
	if result and result.outcome == "refused" then
		return {
			row = { id = id .. "-failed", text = refusedWords(result), tone = "error" },
			actions = offer,
			height = 24,
		}
	end
	local text = "Clears " .. clears
	if saved.expiresAt then
		text ..= " · expires in " .. model.span(saved.expiresAt - now)
	end
	if not saved.usable then
		text ..= " · not usable now"
	end
	return { row = { id = id, text = clip(text), tone = if saved.usable then nil else "muted" }, actions = offer, height = 24 }
end

local function detailEntries(account: Account, now: number): { Entry }
	local hash = hashed(identity(account))
	local entries: { Entry } = {
		{
			row = {
				id = "d-top-" .. hash,
				text = clip(`{PROVIDERS[account.provider] or account.provider} · {account.detail or account.email or account.name}`),
			},
			height = 24,
		},
	}

	local unused = unusedWords(account, now)
	if unused then
		table.insert(entries, { row = { id = "d-unused-" .. hash, text = unused, tone = "accent" }, height = 24 })
	end
	-- The line above already gives the longest one.
	for index, window in account.windows do
		if window == account.main then
			continue
		end
		local slug, label = windowParts(window)
		table.insert(entries, {
			row = {
				id = `d-w{slug}-{index}`,
				label = label,
				text = timePhrase(window, now),
				tone = rowTone(window),
				meter = if window.level == "unknown" then nil else window.used,
				chart = if window.level == "unknown" then nil else marks(nil, window, now),
			},
			height = 24,
		})
	end

	local listed: { [string]: boolean } = {}
	local shown, more = 0, math.max(0, account.resets - #account.savedResets)
	for _, saved in account.savedResets do
		if saved.expiresAt and saved.expiresAt <= now then
			continue
		end
		local key = spendKey(account.resetTarget or account.id, saved.id)
		listed[key] = true
		if shown < MAX_RESET_ROWS then
			shown += 1
			table.insert(entries, resetEntry(account, saved, now))
		else
			more += 1
		end
	end
	-- A spent reset leaves the reading; its outcome stays until the account
	-- closes.
	for key, result in results do
		if result.account == identity(account) and not listed[key] then
			local text, tone = usedWords(result), nil :: string?
			if result.outcome == "refused" then
				text, tone = refusedWords(result), "error"
			elseif result.outcome == "unknown" then
				text, tone = MAYBE_USED, "warn"
			end
			table.insert(entries, {
				row = { id = "r-" .. hashed(key) .. "-done", text = text, tone = tone },
				height = 24,
			})
		end
	end
	if more > 0 then
		table.insert(entries, {
			row = { id = "d-more-" .. hash, text = plural(more, "more saved reset", "more saved resets"), tone = "muted" },
			height = 24,
		})
	elseif RESETTABLE[account.provider] and account.resets == 0 and shown == 0 and next(listed) == nil then
		table.insert(entries, { row = { id = "d-none-" .. hash, text = "No saved resets", tone = "muted" }, height = 24 })
	end
	return entries
end

-- The window whose time matters: the longest, or the one that holds the account
-- back when that is another.
local function timedWindow(account: Account): Window?
	local main, binding = account.main, account.binding
	if main and binding and binding.level ~= "ok" and (binding.level == "error" or binding.level ~= main.level) then
		return binding
	end
	return main
end

-- Saved resets that can be used now, leaving out any that was just tried.
local function usableResets(account: Account, now: number): number
	local usable = 0
	for _, saved in account.savedResets do
		if spendable(account, saved, now) and not unread[spendKey(account.resetTarget :: string, saved.id)] then
			usable += 1
		end
	end
	return usable
end

local function accountBlock(account: Account, group: number, now: number): Block
	local open = openId == identity(account)
	local main, short = account.main, account.short
	local slug, label = "other", "—"
	if main then
		slug, label = windowParts(main)
	end
	local timed = timedWindow(account)
	local text, tone = "no reading", "muted" :: string?
	if account.state == "blocked" then
		text = "refused"
	elseif timed then
		text, tone = timePhrase(timed, now), rowTone(timed)
		if timed ~= main then
			text = timed.name .. " " .. text
		elseif account.unused then
			tone = "accent"
		end
	end
	if account.paused then
		tone = "muted"
	end
	local parts = { "a", account.provider, "w" .. slug }
	if short then
		table.insert(parts, "five")
	end
	-- The stylesheet keeps the main limit's ink calm when another one is why.
	if timed ~= main and main and main.level ~= "error" then
		table.insert(parts, "short")
	end
	local usable = if account.state == "blocked" then 0 else usableResets(account, now)
	if account.paused ~= nil then
		table.insert(parts, "pool")
	end
	if account.paused then
		table.insert(parts, "off")
	end
	if usable > 0 then
		table.insert(parts, "saved")
	end
	table.insert(parts, hashed(identity(account)))
	if open then
		table.insert(parts, "expanded")
	end
	local id = table.concat(parts, "-")
	targets[id] = { open = { account = identity(account) } }
	local actions: { Button } = { { id = "open", label = clip(account.name), selected = open } }
	if account.paused ~= nil then
		-- Drawn as a switch at the end of the line.
		table.insert(actions, {
			id = "pool",
			label = if account.paused then "Paused: OMP takes it last" else "In use: click to pause",
			selected = not account.paused,
		})
		targets[id].pool = { account = identity(account), pause = not account.paused }
	end
	if usable > 0 then
		-- Drawn as a small mark, so that a saved reset is not forgotten.
		table.insert(actions, { id = "saved", label = plural(usable, "saved reset", "saved resets") })
		targets[id].saved = targets[id].open
	end
	local block: Block = {
		account = account,
		group = group,
		hidden = false,
		height = 26,
		rows = { {
			id = id,
			label = label,
			text = text,
			tone = tone,
			meter = if main then main.used else nil,
			chart = if account.state == "blocked"
				then nil
				else marks(short, timed, now, if account.paused then nil else unusedWords(account, now)),
			actions = actions,
		} },
	}

	if open then
		local entries = detailEntries(account, now)
		for index, entry in entries do
			local row = entry.row
			if index == #entries then
				row.id = (row.id :: string) .. "-last"
			end
			if entry.actions then
				local buttons: { Button } = {}
				local acts: { [string]: Action } = {}
				for _, offered in entry.actions do
					table.insert(buttons, offered.button)
					acts[offered.button.id] = offered.action
				end
				row.actions = buttons
				targets[row.id :: string] = acts
			end
			table.insert(block.rows, row)
			block.height += entry.height
		end
		block.height += 8
	elseif account.state ~= "spent" and account.state ~= "blocked" then
		-- A model family's spent limit stops that family on a usable account.
		for index, window in account.windows do
			if window.tier and window ~= main and window.level == "error" then
				local tierSlug, tierLabel = windowParts(window)
				table.insert(block.rows, {
					id = `t-w{tierSlug}-{index}-{hashed(identity(account))}`,
					label = tierLabel,
					text = timePhrase(window, now),
					tone = "error",
					meter = window.used,
					chart = marks(nil, window, now),
				})
				block.height += 22
			end
		end
	end
	return block
end

---- the list --------------------------------------------------------------

local GROUPS = {
	{ id = "g-available", title = "Available", state = "available", short = "available" },
	{ id = "g-low", title = "Nearly used up", state = "low", short = "nearly used up" },
	{ id = "g-spent", title = "Used up", state = "spent", short = "used up" },
	{ id = "g-blocked", title = "Not allowed", state = "blocked", short = "not allowed" },
	{ id = "g-unknown", title = "No reading", state = "unknown", short = "without a reading" },
	{ id = "g-paused", title = "Paused", state = "paused", short = "paused", label = "used last" },
}

local function groupOf(account: Account): string
	return if account.paused then "paused" else account.state
end

-- Within a group, the emptiest first; used up, the first back.
local function before(a: Account, b: Account): boolean
	local first, second = a.backAt or math.huge, b.backAt or math.huge
	if first == second then
		first, second = if a.main then a.main.used or 0 else 0, if b.main then b.main.used or 0 else 0
	end
	if first ~= second then
		return first < second
	end
	return a.name < b.name
end

local function count(accounts: { Account }, state: string): number
	local found = 0
	for _, account in accounts do
		found += if groupOf(account) == state then 1 else 0
	end
	return found
end

local function age(now: number, accounts: { Account }): string?
	local oldest = readAt
	for _, account in accounts do
		if account.measuredAt and (not oldest or account.measuredAt < oldest) then
			oldest = account.measuredAt
		end
	end
	if not oldest then
		return nil
	end
	return if now - oldest < 60000 then "under a minute" else model.span(now - oldest)
end

-- Nothing when all is well: the accounts speak for themselves.
local function headRows(accounts: { Account }, now: number): { WidgetCardRow }
	if not rows then
		return if failure
			then { { id = "head", text = "No quota reading" }, { id = "sub", text = clip(failure), tone = "warn" } }
			else { { id = "head", text = "Reading quota…" } }
	elseif #accounts == 0 then
		return {
			{ id = "head", text = "No account signed in" },
			{ id = "sub", text = "OMP reports no account." },
		}
	elseif failure then
		local old = age(now, accounts)
		local reason = string.gsub(failure, "%.$", "")
		return { {
			id = "stale",
			text = clip(if old then `Reading is {old} old: {reason}` else reason),
			tone = "warn",
		} }
	end
	return {}
end

-- Lines and px the grouped accounts take as they stand.
local function measure(blocks: { Block }): (number, number)
	local count, height = 0, 0
	local unlisted = false
	for group in GROUPS do
		local visible, hidden = false, false
		for _, block in blocks do
			if block.group == group then
				if block.hidden then
					hidden = true
				else
					visible = true
					count += #block.rows
					height += block.height
				end
			end
		end
		-- A group folded away whole shares one closing line instead of a heading.
		if visible then
			count += if hidden then 2 else 1
			height += if hidden then 57 else 35
		elseif hidden then
			unlisted = true
		end
	end
	return count + (if unlisted then 1 else 0), height + (if unlisted then 22 else 0)
end

-- Too many accounts fold into counted lines, from the end of the list; paused
-- ones last, as only their line can resume them. The opened one never does.
local function fold(blocks: { Block }, rowRoom: number, heightRoom: number)
	for _, paused in { false, true } do
		for index = #blocks, 1, -1 do
			local block = blocks[index]
			if (block.account.paused == true) ~= paused then
				continue
			end
			local lines, height = measure(blocks)
			if lines <= rowRoom and height <= heightRoom then
				return
			end
			block.hidden = openId ~= identity(block.account)
		end
	end
end

local function listRows(card: { WidgetCardRow }, accounts: { Account }, headHeight: number, now: number)
	local blocks: { Block } = {}
	for index, group in GROUPS do
		local members: { Account } = {}
		for _, account in accounts do
			if groupOf(account) == group.state then
				table.insert(members, account)
			end
		end
		table.sort(members, before)
		for _, account in members do
			table.insert(blocks, accountBlock(account, index, now))
		end
	end
	fold(blocks, MAX_CARD_ROWS - #card, MAX_CARD_HEIGHT - headHeight)

	local unlisted: { string } = {}
	for index, group in GROUPS do
		local hidden, visible = 0, 0
		for _, block in blocks do
			if block.group ~= index then
				continue
			end
			if block.hidden then
				hidden += 1
				continue
			end
			if visible == 0 then
				table.insert(card, { id = group.id, heading = true, text = group.title, label = group.label })
			end
			visible += 1
			table.move(block.rows, 1, #block.rows, #card + 1, card)
		end
		if visible == 0 then
			if hidden > 0 then
				table.insert(unlisted, `{hidden} {group.short}`)
			end
		elseif hidden > 0 then
			table.insert(card, { id = "fold-" .. group.id, text = `{hidden} more {group.short}`, tone = "muted" })
		end
	end
	if #unlisted > 0 then
		table.insert(card, { id = "fold-rest", text = "Not listed: " .. list(unlisted), tone = "muted" })
	end
end

---- bar --------------------------------------------------------------------

local BAR_ICONS: { [string]: string } = {
	anthropic = "provider-anthropic",
	["openai-codex"] = "provider-openai",
	["google-ai-ultra"] = "provider-google",
}

-- The account the chat on screen uses: how full its main limit is, and its 5h
-- limit. The fill only takes a color for the limit it draws.
local function chatView(account: Account, now: number, card: { WidgetCardRow }): WidgetView
	local main, short = account.main, account.short
	local text = account.name .. " " .. (if main and main.used then model.percent(main.used) else "—")
	if short and short.used then
		text ..= ` · {short.name} {model.percent(short.used)}`
	end
	if failure then
		text ..= ` · {age(now, { account })} old`
	end
	local tone = if account.state == "low" then "low" elseif account.state == "spent" then "empty" else "calm"
	if tone ~= "calm" and account.binding ~= main then
		tone ..= "-short"
	end
	return {
		text = clip(text),
		icon = BAR_ICONS[account.provider],
		value = main and main.used,
		tone = if main and main.used then tone else "idle",
		card = card,
	}
end

-- Without a chat on screen, only the icon, which takes a color when no account
-- has quota to spare. It is named here too: a window that still runs an older
-- version of this plugin offers none.
local function barView(accounts: { Account }, now: number, card: { WidgetCardRow }): WidgetView
	if not rows then
		return { text = if failure then "No quota reading" else "", icon = "gauge", tone = "idle", card = card }
	elseif #accounts == 0 then
		return { text = "No account signed in", icon = "gauge", tone = "idle", card = card }
	end
	for _, account in accounts do
		if followed and account.provider == followed.provider and table.find(account.logins, followed.credentialId) then
			return chatView(account, now, card)
		end
	end
	return {
		text = "",
		icon = "gauge",
		tone = if count(accounts, "available") > 0 then "idle" elseif count(accounts, "low") > 0 then "idle-low" else "idle-empty",
		card = card,
	}
end

---- state ------------------------------------------------------------------

-- Whether the current reading still offers this reset.
local function offered(accounts: { Account }, target: string, credit: string, now: number): (Account?, SavedReset?)
	for _, account in accounts do
		if account.resetTarget == target then
			for _, saved in account.savedResets do
				if saved.id == credit and spendable(account, saved, now) then
					return account, saved
				end
			end
		end
	end
	return nil, nil
end

function widget.rebuild()
	targets = {}
	local now = os.time() * 1000
	local accounts = model.accounts(rows or {}, now)
	for _, account in accounts do
		if account.key and account.paused ~= nil and switching[account.key] ~= nil then
			account.paused = switching[account.key]
		end
	end
	-- A confirmation lapses with time or once its reset is no longer on offer.
	if asking and (now - asking.at >= CONFIRM_MS or not offered(accounts, asking.target, asking.credit, now)) then
		asking = nil
	end
	local card = headRows(accounts, now)
	if notice and now - notice.at < NOTICE_MS then
		table.insert(card, { id = "notice", text = clip(notice.text), tone = "warn" })
	end
	if rows and #accounts > 0 then
		listRows(card, accounts, 31 + 26 * #card, now)
	end
	view = barView(accounts, now, card)
end

local function redraw()
	widget.rebuild()
	tern.chrome.refresh()
end

-- Leaving an account drops its confirmation and the outcomes it showed;
-- an outcome that arrives after it closed waits for it to open again.
local function leave()
	asking = nil
	for key, result in results do
		if result.account == openId then
			results[key] = nil
		end
	end
end

local function spend(target: string, saved: SavedReset, account: string)
	local credit, clears = saved.id, clearsWords(saved)
	local watch = saved.watch
	busy = { target = target, credit = credit }
	local key = spendKey(target, credit)
	results[key] = nil
	redraw()
	quota.spendReset(target, credit, {
		remaining = saved.remaining,
		limitId = watch and watch.limitId,
		used = watch and watch.used,
		resetsAt = watch and watch.resetsAt,
	}, function(outcome, reason)
		busy = nil
		results[key] = { outcome = outcome, reason = reason, account = account, clears = clears, target = target, credit = credit }
		if outcome ~= "refused" then
			unread[key] = true
		end
		redraw()
		refreshNow()
	end)
end

-- Tells OMP which accounts were switched, one call at a time: clicks made
-- meanwhile go together in the next one.
local function tell()
	if telling or next(switching) == nil then
		return
	end
	local sent = table.clone(switching)
	local changes: { quota.Change } = {}
	local listed: { [string]: boolean } = {}
	for _, row in rows or {} do
		local key = row.accountKey
		if key and sent[key] ~= nil and not listed[key] then
			listed[key] = true
			table.insert(changes, { provider = row.provider, identity = row.identity, paused = sent[key] })
		end
	end
	telling = true
	quota.setPaused(changes, function(reason)
		telling = false
		for key, paused in sent do
			if switching[key] == paused then
				switching[key] = nil
			end
		end
		if reason then
			notice = { text = "Account not switched: " .. reason, at = os.time() * 1000 }
		else
			for _, row in rows or {} do
				if row.accountKey and sent[row.accountKey] ~= nil then
					row.paused = sent[row.accountKey]
				end
			end
		end
		redraw()
		if next(switching) then
			tell()
		else
			refreshNow()
		end
	end)
end

local function onAction(event: WidgetActionEvent): boolean
	if event.widget ~= WIDGET_ID then
		return false
	end
	local acts = targets[event.row]
	local action = acts and acts[event.act]
	if not action then
		return false
	end

	if event.act == "pool" then
		switching[action.account] = action.pause :: boolean
		notice = nil
		redraw()
		tell()
		return true
	elseif event.act == "open" or event.act == "saved" then
		leave()
		openId = if openId == action.account then nil else action.account
	elseif event.act == "cancel" then
		asking = nil
	elseif action.target and action.credit and not busy then
		local target, credit = action.target, action.credit
		local now = os.time() * 1000
		local account, saved = offered(model.accounts(rows or {}, now), target, credit, now)
		if not account or not saved or unread[spendKey(target, credit)] then
			return false
		end
		if event.act == "ask" then
			local ask: Ask = {
				target = target,
				credit = credit,
				row = `r-{hashed(spendKey(target, credit))}-ask{hashed(tostring(tern.now()) .. tostring(math.random()))}`,
				at = now,
				shownAt = tern.now(),
			}
			asking = ask
			results[spendKey(target, credit)] = nil
			tern.timer(CONFIRM_MS, function()
				if asking == ask then
					asking = nil
					redraw()
				end
			end)
		elseif event.act == "use" and asking and now - asking.at < CONFIRM_MS
			and (event.row == asking.row or event.row == asking.row .. "-last")
			and asking.target == target and asking.credit == credit
		then
			if tern.now() - asking.shownAt < SETTLE_MS then
				return true
			end
			asking = nil
			spend(target, saved, identity(account))
			return true
		else
			return false
		end
	else
		return false
	end
	redraw()
	return true
end

-- `refresh` takes a fresh reading at once.
function widget.register(refresh: () -> ())
	refreshNow = refresh
	widget.rebuild()
	tern.on("widget_action", onAction)
	tern.chrome.widget(WIDGET_ID, {
		name = "OMP Quota",
		description = "The quota of the account the OMP chat on screen uses, and of every other one",
		icon = "gauge",
		styles = { "bar", "text" },
		render = function()
			return view
		end,
	})
end

-- The login the chat on screen uses, if any.
function widget.follow(login: { provider: string, credentialId: number }?)
	followed = login
	widget.rebuild()
end

-- A failed reading (`reported` nil) keeps the last good one and says how old it is.
function widget.update(reported: { any }?, reason: string?)
	if reported then
		rows = reported
		readAt = os.time() * 1000
		failure = nil
		unread = {}
		-- A later reading can tell what OMP could not.
		for _, result in results do
			if result.outcome == "unknown" then
				result.outcome = quota.verdict(result.target, result.credit)
			end
		end
	else
		failure = reason or "OMP returned no usage."
	end
	widget.rebuild()
end

return widget
