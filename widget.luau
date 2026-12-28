--!strict
-- "What can I still use, and what is about to stop?" The card answers in words,
-- then gives one line per account, grouped by what that means for the reader.
-- A second tab shows what the past week spent.
local quota = require('./quota')
local model = require('./model')

local widget = {}

local WIDGET_ID = "usage"
local PIN_STORE_KEY = "pinnedAccount"
-- Tern drops rows past this.
local MAX_CARD_ROWS = 32
-- The card folds accounts into counted lines to stay about this tall (px).
local MAX_CARD_HEIGHT = 640
local CONFIRM_MS = 15000
-- "Use it" can land where "Use reset" was: a double click must not reach it.
local SETTLE_MS = 700
local MAX_RESET_ROWS = 4
-- Ready accounts that stay listed until spent ones have folded too.
local KEPT_READY = 2
-- Characters that fit the foot's signed-out line beside the reading's age.
local FOOT_ROOM = 44
local MAX_TEXT = 200
local HOUR = 3600000
local DAY = 24 * HOUR

local PROVIDERS: { [string]: { name: string, icon: string } } = {
	anthropic = { name = "Anthropic", icon = "provider-anthropic" },
	["openai-codex"] = { name = "OpenAI", icon = "provider-openai-codex" },
}
local PROVIDER_ORDER = { "anthropic", "openai-codex" }
-- Window names the stylesheet draws in their own column, from the row id.
local STYLED_WINDOWS: { [string]: boolean } = { ["5h"] = true, ["7d"] = true, ["30d"] = true, Fable = true }

type Account = model.Account
type Window = model.Window
type SavedReset = model.SavedReset
type SignedOut = { provider: string, email: string? }
type Button = { id: string, label: string, selected: boolean? }
-- What a row's button does, kept here so no durable id reaches the card.
type Action = { account: string, key: string?, target: string?, credit: string? }
type Spend = { target: string, credit: string }
type Ask = { target: string, credit: string, row: string, at: number, shownAt: number }
type Result = { outcome: quota.Outcome, reason: string?, account: string, clears: string, target: string, credit: string }
-- One account's lines on the card, and their height in px.
type Block = { account: Account, rows: { WidgetCardRow }, height: number, hidden: boolean, group: number }

local rows: { any }? = nil
local signedOut: { SignedOut } = {}
-- Why the latest reading failed, while the last good one stays up.
local failure: string? = nil
local readAt: number? = nil
local history: quota.History? = nil
local historyFailed = false

local tab = "now"
-- The account whose details are unfolded; not kept across restarts.
local openId: string? = nil
local pinnedKey: string? = nil
local asking: Ask? = nil
local busy: Spend? = nil
local results: { [string]: Result } = {}
-- Resets tried since the last good reading, which may still offer them.
local unread: { [string]: boolean } = {}
local refreshNow: () -> () = function() end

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

local function isPinned(account: Account): boolean
	return account.key ~= nil and account.key == pinnedKey
end

local function identity(account: Account): string
	return account.key or account.id
end

---- words about time -------------------------------------------------------

-- A run-out time is an estimate and is worded as one.
local function lasts(window: Window, now: number): string
	return model.estimate((window.runsOutAt :: number) - now) .. " left"
end

local function inEstimate(window: Window, now: number): string
	return "in " .. model.estimate((window.runsOutAt :: number) - now)
end

-- The one time that matters: when it comes back, how long it lasts, or when it
-- starts over.
local function timePhrase(window: Window, now: number, preferReset: boolean): string
	local resetsAt = window.resetsAt
	if window.level == "unknown" then
		return "no reading"
	elseif window.level == "error" then
		return if resetsAt and resetsAt > now then "back in " .. model.span(resetsAt - now) else "used up"
	elseif window.runsOutAt and not preferReset then
		return lasts(window, now)
	elseif resetsAt then
		return if resetsAt > now then "resets in " .. model.span(resetsAt - now) else "reset due"
	end
	return "no reset time"
end

local function rowTone(window: Window): string?
	return if window.level == "error" then "error"
		elseif window.level == "warn" then "warn"
		elseif window.level == "unknown" then "muted"
		else nil
end

---- account rows -----------------------------------------------------------

-- A one-bar chart with one mark; the stylesheet lays it down into a meter whose
-- tick is the share of the window already past.
local function meter(window: Window): WidgetCardChart?
	local used = window.used
	if not used or window.level == "unknown" then
		return nil
	end
	local marks: { WidgetCardBar }? = nil
	if window.elapsed and window.level ~= "error" then
		marks = { { value = window.elapsed, title = model.percent(window.elapsed) .. " of the time has passed" } }
	end
	return {
		kind = "bars",
		series = { { value = used, tone = rowTone(window), title = model.percent(used) .. " used" } },
		marks = marks,
		min = 0,
		max = 1,
	}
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
	local who: Action = { account = account.id, key = account.key, target = target, credit = saved.id }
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
	local provider = PROVIDERS[account.provider]
	local pin: { { button: Button, action: Action } }? = nil
	if account.key then
		local pinned = isPinned(account)
		pin = { {
			button = { id = if pinned then "unpin" else "pin", label = if pinned then "Unpin from bar" else "Pin to bar" },
			action = { account = account.id, key = account.key },
		} }
	end
	local entries: { Entry } = {
		{
			row = {
				id = "d-top-" .. hash,
				text = clip(`{if provider then provider.name else account.provider} · {account.email or account.name}`),
			},
			actions = pin,
			height = 24,
		},
	}

	for index, window in account.windows do
		local slug, label = windowParts(window)
		table.insert(entries, {
			row = {
				id = `d-w{slug}-{index}`,
				label = label,
				-- The line above already says how long the binding window lasts.
				text = timePhrase(window, now, window == account.binding),
				tone = rowTone(window),
				chart = meter(window),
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
	elseif account.resets == 0 and shown == 0 and next(listed) == nil then
		table.insert(entries, { row = { id = "d-none-" .. hash, text = "No saved resets", tone = "muted" }, height = 24 })
	end
	return entries
end

local function accountBlock(account: Account, group: number, now: number): Block
	local open = openId == identity(account)
	local binding = account.binding
	local slug, label = "other", "—"
	if binding then
		slug, label = windowParts(binding)
	end
	local id = `a-{account.provider}-w{slug}-{hashed(identity(account))}{if open then "-expanded" else ""}{if isPinned(account) then "-pin" else ""}`
	targets[id] = { open = { account = identity(account), key = account.key } }
	local block: Block = {
		account = account,
		group = group,
		hidden = false,
		height = 26,
		rows = { {
			id = id,
			label = label,
			text = if account.state == "blocked" then "refused by its organisation"
				elseif binding then timePhrase(binding, now, false)
				else "no reading",
			tone = if account.state == "blocked" or not binding then "muted" else rowTone(binding),
			chart = if binding then meter(binding) else nil,
			actions = { { id = "open", label = clip(account.name), selected = open } },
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
			if window.tier and window ~= binding and window.level == "error" then
				local tierSlug, tierLabel = windowParts(window)
				table.insert(block.rows, {
					id = `t-w{tierSlug}-{index}-{hashed(identity(account))}`,
					label = tierLabel,
					text = timePhrase(window, now, false),
					tone = "error",
					chart = meter(window),
				})
				block.height += 22
			end
		end
	end
	return block
end

---- the Now tab ------------------------------------------------------------

local GROUPS = {
	{ id = "g-out", title = "Running out", states = { running = true, low = true }, short = "running out" },
	{ id = "g-ready", title = "Ready", states = { ready = true }, short = "ready" },
	{ id = "g-spent", title = "Used up", states = { spent = true }, short = "used up" },
	{ id = "g-blocked", title = "Not allowed", states = { blocked = true }, short = "not allowed" },
	{ id = "g-unknown", title = "No reading", states = { unknown = true }, short = "without a reading" },
}

local RANK: { [string]: number } = { running = 1, low = 1, ready = 2, spent = 3, blocked = 4, unknown = 5 }

-- By group first. Running out: the soonest to stop. Ready: the most room. Used
-- up: the first back.
local function before(a: Account, b: Account): boolean
	local rank = RANK[a.state]
	if rank ~= RANK[b.state] then
		return rank < RANK[b.state]
	end
	local x, y = a.binding, b.binding
	if x and y and rank <= 3 then
		local first, second
		if rank == 3 then
			first, second = a.backAt or math.huge, b.backAt or math.huge
		elseif rank == 2 then
			first, second = x.used or 0, y.used or 0
		else
			first, second = x.runsOutAt or math.huge, y.runsOutAt or math.huge
			if first == second then
				first, second = -(x.used or 0), -(y.used or 0)
			end
		end
		if first ~= second then
			return first < second
		end
	end
	return a.name < b.name
end

type Answer = {
	ready: number,
	-- Accounts that run dry before their reset, soonest first.
	stopping: { Account },
	-- Accounts running out, nearly spent or spent that a saved reset unblocks.
	rescuable: { Account },
	nextBack: Account?,
	lowest: Account?,
}

local function answer(accounts: { Account }): Answer
	local found: Answer = { ready = 0, stopping = {}, rescuable = {}, nextBack = nil, lowest = nil }
	for _, account in accounts do
		if account.state == "ready" then
			found.ready += 1
		elseif account.state == "spent" then
			local best = found.nextBack
			if not best or (account.backAt or math.huge) < (best.backAt or math.huge) then
				found.nextBack = account
			end
		elseif account.state == "low" and not found.lowest then
			found.lowest = account
		end
		local binding = account.binding
		if (account.state == "running" or account.state == "low") and binding and binding.runsOutAt then
			table.insert(found.stopping, account)
		end
		if account.rescue and (account.state == "running" or account.state == "low" or account.state == "spent") then
			table.insert(found.rescuable, account)
		end
	end
	table.sort(found.stopping, before)
	table.sort(found.rescuable, before)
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

local function headRows(accounts: { Account }, found: Answer, now: number): { WidgetCardRow }
	if not rows then
		if failure then
			return {
				{ id = "head", text = "No quota reading" },
				{ id = "sub", text = clip(failure), tone = "warn" },
			}
		end
		return { { id = "head", text = "Reading quota…" } }
	elseif #accounts == 0 then
		return {
			{ id = "head", text = "No account signed in" },
			{ id = "sub", text = "OMP reports no Anthropic or OpenAI account." },
		}
	end

	local head: { WidgetCardRow } = {
		{
			id = "head",
			text = if found.ready == 0 then "No account is ready"
				elseif found.ready == 1 then "1 account is ready"
				else `{found.ready} accounts are ready`,
		},
	}

	local first = found.stopping[1]
	local sub: string, tone: string? = "Nothing runs out before its reset", nil
	if first then
		local window = first.binding :: Window
		sub = if #found.stopping == 1
			then `{first.name} runs out {inEstimate(window, now)}, before it resets`
			else `{first.name} runs out first, {inEstimate(window, now)}`
		tone = "warn"
	elseif found.lowest then
		sub, tone = `{found.lowest.name} is nearly used up`, "warn"
	elseif found.ready == 0 and found.nextBack and found.nextBack.backAt then
		sub = `{found.nextBack.name} is back in {model.span(found.nextBack.backAt - now)}`
	end
	table.insert(head, { id = "sub", text = clip(sub), tone = tone })

	local rescuable = found.rescuable
	if #rescuable > 0 then
		local text = if #rescuable == 1 then `{rescuable[1].name} can use a saved reset`
			elseif #rescuable == 2 then `{rescuable[1].name} and {rescuable[2].name} can use a saved reset`
			else `{#rescuable} accounts can use a saved reset`
		table.insert(head, { id = "rescue", text = clip(text) })
	end

	if failure then
		local old = age(now, accounts)
		local reason = string.gsub(failure, "%.$", "")
		table.insert(head, {
			id = "stale",
			text = clip(if old then `Reading is {old} old: {reason}` else reason),
			tone = "warn",
		})
	end
	return head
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

-- Calm accounts fold into a counted line before any that need attention; the
-- two with the most room stay longer, being what one can still use. The opened
-- and the pinned account never fold.
local function fold(blocks: { Block }, rowRoom: number, heightRoom: number)
	local position: { [Block]: number } = {}
	local rank: { [Block]: number } = {}
	local ready = 0
	for index, block in blocks do
		position[block] = index
		local account = block.account
		if account.state == "ready" then
			ready += 1
			rank[block] = if ready <= KEPT_READY then 4 else 1
		else
			rank[block] = if account.state == "unknown" or account.state == "blocked" then 2
				elseif account.state == "spent" then (if account.rescue then 5 else 3)
				else 6
		end
	end
	local order = table.clone(blocks)
	table.sort(order, function(a, b)
		if rank[a] ~= rank[b] then
			return rank[a] < rank[b]
		end
		return position[a] > position[b]
	end)
	for _, block in order do
		local count, height = measure(blocks)
		if count <= rowRoom and height <= heightRoom then
			return
		end
		if openId ~= identity(block.account) and not isPinned(block.account) then
			block.hidden = true
		end
	end
end

local function nowRows(card: { WidgetCardRow }, accounts: { Account }, headHeight: number, now: number)
	local blocks: { Block } = {}
	for index, group in GROUPS do
		local members: { Account } = {}
		for _, account in accounts do
			if (group.states :: { [string]: boolean })[account.state] then
				table.insert(members, account)
			end
		end
		table.sort(members, before)
		for _, account in members do
			table.insert(blocks, accountBlock(account, index, now))
		end
	end
	-- One row and its height stay free for the foot.
	fold(blocks, MAX_CARD_ROWS - #card - 1, MAX_CARD_HEIGHT - headHeight - 33)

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
				table.insert(card, { id = group.id, heading = true, text = group.title })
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

---- the Past week tab ------------------------------------------------------

local function localOffset(ms: number): number
	local seconds = ms // 1000
	-- `os.time` reads a date table as UTC, so local fields give the offset.
	return (os.time(os.date("*t", seconds) :: any) - seconds) * 1000
end

local function midnightAfter(ms: number): number
	local offset = localOffset(ms)
	return ((ms + offset) // DAY + 1) * DAY - offset
end

local function share(fraction: number): string
	return string.format("%d%%", if fraction > 0 then math.max(1, math.round(fraction * 100)) else 0)
end

type Member = { account: Account, days: { number }, sum: number }
type Section = { provider: string, length: string, members: { Member }, shown: number }

local function weekRows(card: { WidgetCardRow }, accounts: { Account }, headHeight: number, now: number)
	if not history then
		table.insert(card, {
			id = "w-empty",
			text = if historyFailed then "OMP could not read the past week." else "Reading the past week…",
			tone = "muted",
		})
		return
	end
	-- Seven calendar days ending today.
	local today = midnightAfter(now) - DAY
	local starts = table.create(7, 0)
	local axis: { WidgetCardBar } = {}
	for day = 1, 7 do
		starts[day] = midnightAfter(today - (7 - day) * DAY - 12 * HOUR)
		axis[day] = { value = 0, title = os.date("%a", (starts[day] + 12 * HOUR) // 1000) :: string }
	end

	local sections: { Section } = {}
	local unmatched = 0
	for _, provider in PROVIDER_ORDER do
		for _, length in { "7d", "30d" } do
			local members: { Member } = {}
			for _, account in accounts do
				if account.provider ~= provider then
					continue
				end
				-- The account's shared weekly or monthly limit; 5h and tier limits are not spending.
				local shared: Window? = nil
				for _, window in account.windows do
					if not window.tiered and (window.name == "7d" or window.name == "30d")
						and (not shared or (window.spanMs or 0) > (shared.spanMs or 0))
					then
						shared = window
					end
				end
				if not shared or shared.name ~= length then
					continue
				end
				local readings = shared.readings
				if not readings then
					unmatched += 1
					continue
				end
				local member: Member = { account = account, days = table.create(7, 0), sum = 0 }
				for day = 1, 7 do
					member.days[day] = model.spent(readings, starts[day], if day == 7 then now else starts[day + 1])
					member.sum += member.days[day]
				end
				table.insert(members, member)
			end
			if #members > 0 then
				table.sort(members, function(a, b)
					if a.sum ~= b.sum then
						return a.sum > b.sum
					end
					return a.account.name < b.account.name
				end)
				table.insert(sections, { provider = provider, length = length, members = members, shown = #members })
			end
		end
	end

	table.insert(card, { id = "days", text = " ", chart = { series = axis, max = 1 } })

	-- The smallest spenders fold first.
	local function measure(): (number, number)
		local count, height = 0, 26 + (if unmatched > 0 then 22 else 0)
		for _, section in sections do
			count += 2 + section.shown
			height += 35 + 46 + 20 * section.shown
			if section.shown < #section.members then
				count += 1
				height += 22
			end
		end
		return count + (if unmatched > 0 then 1 else 0), height
	end
	while true do
		local count, height = measure()
		if count <= MAX_CARD_ROWS - #card - 1 and height <= MAX_CARD_HEIGHT - headHeight - 33 then
			break
		end
		local smallest: Section? = nil
		for _, section in sections do
			if section.shown > 0
				and (not smallest or section.members[section.shown].sum < smallest.members[smallest.shown].sum)
			then
				smallest = section
			end
		end
		if not smallest then
			break
		end
		smallest.shown -= 1
	end

	for _, section in sections do
		local totals = table.create(7, 0)
		local peak, accountPeak, total = 0, 0, 0
		for _, member in section.members do
			for day, value in member.days do
				totals[day] += value
				accountPeak = math.max(accountPeak, value)
			end
			total += member.sum
		end
		for _, value in totals do
			peak = math.max(peak, value)
		end
		local unit = if section.length == "7d" then "weekly" else "monthly"
		local key = section.provider .. section.length
		table.insert(card, {
			id = "w-head-" .. key,
			heading = true,
			text = (PROVIDERS[section.provider] :: any).name,
			label = string.format("%.1f %s %s spent", total, unit, if string.format("%.1f", total) == "1.0" then "quota" else "quotas"),
		})
		local bars: { WidgetCardBar } = {}
		for day = 1, 7 do
			local named: { string } = {}
			for _, member in section.members do
				if member.days[day] >= 0.005 then
					table.insert(named, member.account.name .. " " .. share(member.days[day]))
				end
			end
			local date = os.date("%a %d %b", (starts[day] + 12 * HOUR) // 1000) :: string
			local title = `{if day == 7 then "Today" else date}: {share(totals[day])} of one {unit} quota`
			if #named > 0 then
				title ..= ` ({table.concat(named, ", ")})`
			end
			bars[day] = { value = totals[day], title = clip(title) }
		end
		table.insert(card, {
			id = "w-total-" .. key,
			label = "All",
			-- The heading gives the total; this is the height of the tallest bar.
			text = "peak " .. share(peak),
			chart = { series = bars, max = math.max(peak, 0.01) },
		})
		for index = 1, section.shown do
			local member = section.members[index]
			local days: { WidgetCardBar } = {}
			for day = 1, 7 do
				days[day] = {
					value = member.days[day],
					title = `{member.account.name}, {if day == 7 then "today" else axis[day].title}: {share(member.days[day])}`,
				}
			end
			table.insert(card, {
				id = "w-acct-" .. hashed(identity(member.account)),
				label = clip(member.account.name),
				text = share(member.sum),
				chart = { series = days, max = math.max(accountPeak, 0.01) },
			})
		end
		local hidden = #section.members - section.shown
		if hidden > 0 then
			table.insert(card, {
				id = "w-fold-" .. key,
				text = plural(hidden, "account that spent less", "accounts that spent less"),
				tone = "muted",
			})
		end
	end
	if unmatched > 0 then
		table.insert(card, {
			id = "w-unmatched",
			text = "No history for " .. plural(unmatched, "account", "accounts"),
			tone = "muted",
		})
	end
end

---- foot and bar -----------------------------------------------------------

local function signedOutLine(): string?
	local count = #signedOut
	if count == 0 then
		return nil
	end
	local names: { string } = {}
	for _, login in signedOut do
		local name = login.email and string.match(login.email, "^[^@]+")
		if name and not table.find(names, name) then
			table.insert(names, name)
		end
	end
	if #names == count then
		local text = `{list(names)} {if count > 1 then "are" else "is"} signed out`
		if (utf8.len(text) or #text) <= FOOT_ROOM then
			return text
		end
	end
	return plural(count, "login is", "logins are") .. " signed out"
end

local function footRow(accounts: { Account }, now: number): WidgetCardRow
	local old = age(now, accounts)
	local read = if not old then "Not read yet"
		elseif failure then `Read {old} ago`
		elseif old == "under a minute" then "Updated just now"
		else `Updated {old} ago`
	local out = signedOutLine()
	return { id = "foot", heading = true, text = out or read, label = if out then read else nil }
end

local function barView(accounts: { Account }, found: Answer, now: number, card: { WidgetCardRow }): WidgetView
	local old = if failure and rows then age(now, accounts) else nil
	local stale = if old then ` · {old} old` else ""
	if pinnedKey then
		for _, account in accounts do
			local binding = account.binding
			if isPinned(account) and account.state == "blocked" then
				return { text = `{account.name} · refused by its organisation`, tone = "muted", card = card }
			elseif isPinned(account) and binding and binding.used then
				local provider = PROVIDERS[account.provider]
				local tone = rowTone(binding)
				return {
					text = `{account.name} {binding.name} {model.percent(binding.used)} · {timePhrase(binding, now, false)}{stale}`,
					icon = if provider then provider.icon else nil,
					value = binding.used,
					tone = "pinned" .. (if tone then "-" .. tone else ""),
					card = card,
				}
			end
		end
		return {
			text = if not rows and not failure then "Reading quota…" else "Pinned account has no reading",
			tone = "muted",
			card = card,
		}
	end
	if not rows then
		return { text = if failure then "No quota reading" else "Reading quota…", tone = "muted", card = card }
	elseif #accounts == 0 then
		return { text = "No account signed in", tone = "muted", card = card }
	end
	local text, tone = if found.ready == 0 then "none ready" else `{found.ready} ready`, "calm"
	local first = found.stopping[1]
	if first then
		text ..= ` · {first.name} {lasts(first.binding :: Window, now)}`
		tone = "stopping"
	elseif found.ready == 0 and found.nextBack and found.nextBack.backAt then
		text ..= ` · {found.nextBack.name} back in {model.span(found.nextBack.backAt - now)}`
		tone = "empty"
	end
	return { text = text .. stale, tone = tone, card = card }
end

---- state ------------------------------------------------------------------

local function readPin(): boolean
	local ok, key = pcall(tern.kv.get, PIN_STORE_KEY)
	if not ok then
		tern.log.warn("Could not read the OMP quota pin.")
		return false
	end
	pinnedKey = if type(key) == "string" and #key == 64 and string.match(key, "^[0-9a-f]+$") then key else nil
	return true
end

local function currentAccounts(now: number): { Account }
	return model.accounts(rows or {}, now, function(row)
		return if history and row.historyKey then history[row.historyKey] else nil
	end)
end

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
	local accounts = currentAccounts(now)
	-- A confirmation lapses with time or once its reset is no longer on offer.
	if asking and (now - asking.at >= CONFIRM_MS or not offered(accounts, asking.target, asking.credit, now)) then
		asking = nil
	end
	local found = answer(accounts)

	local card = headRows(accounts, found, now)
	local headHeight = 31 + 19 + 22 + 18 * (#card - 1)
	if rows and #accounts > 0 then
		table.insert(card, {
			id = "tabs",
			tabs = true,
			actions = {
				{ id = "now", label = "Now", selected = tab == "now" },
				{ id = "week", label = "Past week", selected = tab == "week" },
			},
		})
		headHeight += 34
		if tab == "now" then
			nowRows(card, accounts, headHeight, now)
		else
			weekRows(card, accounts, headHeight, now)
		end
	end
	-- The head already says so when nothing was ever read.
	if rows then
		table.insert(card, footRow(accounts, now))
	end
	view = barView(accounts, found, now, card)
end

local function redraw()
	widget.rebuild()
	tern.chrome.refresh()
end

-- Leaving an account or a tab drops its confirmation and the outcomes it showed;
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

local function onAction(event: WidgetActionEvent): boolean
	if event.widget ~= WIDGET_ID then
		return false
	end
	if event.row == "tabs" then
		if event.act ~= "now" and event.act ~= "week" then
			return false
		end
		if tab ~= event.act then
			leave()
			tab = event.act
		end
		redraw()
		return true
	end
	local acts = targets[event.row]
	local action = acts and acts[event.act]
	if not action then
		return false
	end

	if event.act == "open" then
		leave()
		openId = if openId == action.account then nil else action.account
	elseif event.act == "pin" or event.act == "unpin" then
		if not readPin() then
			return false
		end
		local key = if event.act == "pin" then action.key else nil
		-- If the persisted pin changed, don't clear another account's pin.
		if event.act == "pin" or action.key == pinnedKey then
			if not pcall(tern.kv.set, PIN_STORE_KEY, key) then
				tern.log.warn("Could not save the OMP quota pin.")
				return false
			end
			pinnedKey = key
		end
	elseif event.act == "cancel" then
		asking = nil
	elseif action.target and action.credit and not busy then
		local target, credit = action.target, action.credit
		local now = os.time() * 1000
		local account, saved = offered(currentAccounts(now), target, credit, now)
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
	readPin()
	widget.rebuild()
	tern.on("widget_action", onAction)
	tern.chrome.widget(WIDGET_ID, {
		name = "OMP Quota",
		description = "Accounts ready and the first to run out, or the pinned account",
		icon = "gauge",
		styles = { "bar", "text" },
		render = function()
			return view
		end,
	})
end

-- A failed reading (`reported` nil) keeps the last good one and says how old it is.
function widget.update(reported: { any }?, reason: string?, reportedSignedOut: { SignedOut }?)
	if reported then
		rows = reported
		signedOut = reportedSignedOut or {}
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
	readPin()
	widget.rebuild()
end

function widget.history(reported: quota.History?)
	if reported then
		history = reported
	end
	historyFailed = reported == nil
	widget.rebuild()
end

return widget
