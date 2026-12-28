--!strict
-- "What can I still use, and what is about to stop?": the answer in words,
-- then one line per account, grouped by what it means for the reader.
local model = require('./model')

local widget = {}

local WIDGET_ID = "usage"
local PIN_STORE_KEY = "pinnedAccount"
local MAX_CARD_ROWS = 32
local MAX_TEXT = 200

local PROVIDERS: { [string]: { full: string, icon: string } } = {
	anthropic = { full = "Anthropic", icon = "provider-anthropic" },
	["openai-codex"] = { full = "OpenAI", icon = "provider-openai-codex" },
}
-- Window names the stylesheet draws in their own column, from the row id.
local STYLED_WINDOWS: { [string]: boolean } = { ["5h"] = true, ["7d"] = true, ["30d"] = true, Fable = true }

type Account = model.Account
type Window = model.Window
type SignedOut = { provider: string, email: string? }
type Target = { account: string, act: string }

local accounts: { Account } = {}
local signedOut: { SignedOut } = {}
local loading = true
-- Why the latest fetch failed, while the last good reading stays up.
local failure: string? = nil
local fetchedAt: number? = nil
local pinnedKey: string? = nil
-- The account whose details are unfolded; not kept across restarts.
local openId: string? = nil
local view: WidgetView = { text = "Reading quotas…", tone = "muted" }
local actionTargets: { [string]: Target } = {}
-- Keeps durable identities out of row ids and card events.
local actionSalt = tostring(tern.now()) .. ":" .. tostring(math.random())

local function clip(text: string): string
	return if #text <= MAX_TEXT then text else string.sub(text, 1, MAX_TEXT - 3) .. "…"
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

local function isPinned(account: Account): boolean
	return account.key ~= nil and account.key == pinnedKey
end

-- The one time that matters: when it comes back, how long it lasts, or when it
-- starts over.
local function timePhrase(window: Window, now: number, preferReset: boolean): string
	local resetsAt, runsOutAt = window.resetsAt, window.runsOutAt
	if window.level == "unknown" then
		return "no reading"
	elseif window.level == "error" then
		return if resetsAt and resetsAt > now then "back in " .. model.span(resetsAt - now) else "used up"
	elseif runsOutAt and not preferReset then
		return model.span(runsOutAt - now) .. " left"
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

-- A one-bar chart with one mark; the stylesheet lays it down into a meter whose
-- tick is the share of the window already past.
local function meter(window: Window): WidgetCardChart?
	local used = window.used
	if not used or window.level == "unknown" then
		return nil
	end
	local tone = rowTone(window)
	local marks: { WidgetCardBar }? = nil
	if window.elapsed and window.level ~= "error" then
		marks = { { value = window.elapsed, title = model.percent(window.elapsed) .. " of the time has passed" } }
	end
	return {
		kind = "bars",
		series = { { value = used, tone = tone, title = model.percent(used) .. " used" } },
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

local function accountRows(card: { WidgetCardRow }, account: Account, now: number)
	local hash = string.sub(tern.sha256(actionSalt .. ":" .. (account.key or account.id)), 1, 16)
	local open = openId == account.id
	local pinned = isPinned(account)
	local binding = account.binding

	local slug, label = "other", "—"
	if binding then
		slug, label = windowParts(binding)
	end
	local id = `a-{account.provider}-w{slug}-{hash}{if open then "-expanded" else ""}{if pinned then "-pin" else ""}`
	actionTargets[id] = { account = account.id, act = "open" }
	table.insert(card, {
		id = id,
		label = label,
		text = if binding then timePhrase(binding, now, false) else "no reading",
		tone = if binding then rowTone(binding) else "muted",
		chart = if binding then meter(binding) else nil,
		actions = { { id = "open", label = clip(account.name), selected = open } },
	})
	if not open then
		return
	end

	local pinId = "d-top-" .. hash
	local actions: { { id: string, label: string } }? = nil
	if account.key then
		local act = if pinned then "unpin" else "pin"
		actions = { { id = act, label = if pinned then "Unpin from bar" else "Pin to bar" } }
		actionTargets[pinId] = { account = account.id, act = act }
	end
	local provider = PROVIDERS[account.provider]
	table.insert(card, {
		id = pinId,
		text = clip(`{if provider then provider.full else account.provider} · {account.email or account.name}`),
		actions = actions,
	})

	for index, window in account.windows do
		local windowSlug, windowLabel = windowParts(window)
		table.insert(card, {
			id = `d-w{windowSlug}-{index}`,
			label = windowLabel,
			-- The line above already says how long the binding window lasts.
			text = timePhrase(window, now, window == binding),
			tone = rowTone(window),
			chart = meter(window),
		})
	end

	local resets = "No saved resets"
	if account.resets > 0 then
		resets = `{account.resets} saved {if account.resets == 1 then "reset" else "resets"}`
		local usable = account.usableResets
		if usable then
			resets ..= if usable == 0 then ", none usable now"
				elseif usable >= account.resets then ", usable now"
				else `, {usable} usable`
		end
		local expiry = account.resetExpiries[1]
		if expiry then
			resets ..= ` · {if account.resets == 1 then "expires" else "first expires"} in {model.span(expiry - now)}`
		end
	end
	table.insert(card, { id = "d-end-" .. hash, text = resets, tone = "muted" })
end

local GROUPS = {
	{ id = "g-out", title = "Running out", states = { running = true, low = true } },
	{ id = "g-ready", title = "Ready", states = { ready = true } },
	{ id = "g-spent", title = "Used up", states = { spent = true } },
	{ id = "g-unknown", title = "No reading", states = { unknown = true } },
}

-- Running out: the soonest to stop first. Ready: the most room first. Used up:
-- the first back first.
local function before(a: Account, b: Account): boolean
	local x, y = a.binding, b.binding
	if x and y then
		if a.state == "spent" then
			local back, other = a.backAt or math.huge, b.backAt or math.huge
			if back ~= other then
				return back < other
			end
		elseif a.state ~= "ready" then
			local dry, other = x.runsOutAt or math.huge, y.runsOutAt or math.huge
			if dry ~= other then
				return dry < other
			elseif x.used ~= y.used then
				return (x.used or 0) > (y.used or 0)
			end
		elseif x.used ~= y.used then
			return (x.used or 0) < (y.used or 0)
		end
	end
	return a.name < b.name
end

type Answer = {
	ready: number,
	-- Accounts that run dry before their reset, soonest first.
	stopping: { Account },
	-- The used-up account that returns first.
	nextBack: Account?,
	lowest: Account?,
}

local function answer(): Answer
	local result: Answer = { ready = 0, stopping = {}, nextBack = nil, lowest = nil }
	for _, account in accounts do
		if account.state == "ready" then
			result.ready += 1
		elseif account.state == "spent" then
			local best = result.nextBack
			if not best or (account.backAt or math.huge) < (best.backAt or math.huge) then
				result.nextBack = account
			end
		elseif account.state == "low" and not result.lowest then
			result.lowest = account
		end
		local binding = account.binding
		if account.state ~= "spent" and binding and binding.runsOutAt then
			table.insert(result.stopping, account)
		end
	end
	table.sort(result.stopping, before)
	return result
end

local function left(account: Account, now: number): string
	local binding = account.binding
	return if binding and binding.runsOutAt then model.span(binding.runsOutAt - now) else ""
end

local function headline(card: { WidgetCardRow }, found: Answer, now: number)
	if loading then
		table.insert(card, { id = "head", text = "Reading quotas…" })
		return
	elseif #accounts == 0 then
		table.insert(card, { id = "head", text = "No quota reading" })
		table.insert(card, { id = "sub", text = clip(failure or "OMP has no Anthropic or OpenAI account."), tone = if failure then "warn" else nil })
		return
	end

	table.insert(card, {
		id = "head",
		text = if found.ready == 0 then "No account has room"
			elseif found.ready == 1 then "1 account has room"
			else `{found.ready} accounts have room`,
	})

	local first = found.stopping[1]
	local sub: string, tone: string? = "Nothing runs out before its reset", nil
	if first then
		sub = if #found.stopping == 1
			then `{first.name} runs out in {left(first, now)}, before it resets`
			else `{first.name} runs out first, in {left(first, now)}`
		tone = "warn"
	elseif found.lowest then
		sub, tone = `{found.lowest.name} is nearly used up`, "warn"
	elseif found.ready == 0 and found.nextBack and found.nextBack.backAt then
		sub = `{found.nextBack.name} is back in {model.span(found.nextBack.backAt - now)}`
	end
	table.insert(card, { id = "sub", text = clip(sub), tone = tone })

	-- A saved reset matters only to an account that is stopping or stopped.
	for _, account in accounts do
		local binding = account.binding
		local usable = account.usableResets
		if usable and usable > 0 and binding and (binding.runsOutAt or account.state == "low" or account.state == "spent") then
			table.insert(card, {
				id = "note-reset",
				text = clip(`{account.name} has {if usable == 1 then "a saved reset" else `{usable} saved resets`} usable now`),
			})
			break
		end
	end
	-- A tier's own limit stops one model family on an otherwise usable account.
	local without: { string } = {}
	local tier = ""
	for _, account in accounts do
		if account.state ~= "spent" then
			for _, window in account.windows do
				if window.tiered and window.level == "error" then
					tier = window.name
					table.insert(without, account.name)
				end
			end
		end
	end
	if #without > 0 then
		table.insert(card, { id = "note-tier", text = clip(`{tier} is used up on {table.concat(without, ", ")}`), tone = "warn" })
	end
end

local function age(now: number): string
	local oldest = fetchedAt
	for _, account in accounts do
		if account.measuredAt and (not oldest or account.measuredAt < oldest) then
			oldest = account.measuredAt
		end
	end
	local ago = if not oldest then "" elseif now - oldest < 60000 then "just now" else model.span(now - oldest) .. " ago"
	if failure and #accounts > 0 then
		return `Refresh failed · read {ago}`
	end
	return if oldest then "Updated " .. ago else "Not read yet"
end

local function foot(card: { WidgetCardRow }, now: number)
	local names: { string } = {}
	local unnamed = 0
	for _, login in signedOut do
		local name = login.email and string.match(login.email, "^[^@]+")
		if name then
			table.insert(names, name)
		elseif PROVIDERS[login.provider] then
			unnamed += 1
		end
	end
	if unnamed > 0 then
		table.insert(names, `{unnamed} {if unnamed == 1 then "login" else "logins"}`)
	end
	local out: string? = nil
	if #names > 0 then
		local plural = #names > 1 or unnamed > 1
		local last = table.remove(names) :: string
		local list = if #names == 0 then last else table.concat(names, ", ") .. " and " .. last
		out = `{list} {if plural then "are" else "is"} signed out`
	end
	local read = age(now)
	table.insert(card, {
		id = "foot",
		heading = true,
		text = clip(out or read),
		label = if out then clip(read) else nil,
		tone = if failure then "warn" else nil,
	})
end

local function barView(found: Answer, now: number, card: { WidgetCardRow }): WidgetView
	if pinnedKey then
		for _, account in accounts do
			local binding = account.binding
			if isPinned(account) and binding and binding.used then
				local provider = PROVIDERS[account.provider]
				local time = timePhrase(binding, now, false)
				local tone = rowTone(binding)
				return {
					text = `{account.name} {binding.name} {model.percent(binding.used)} · {time}`,
					icon = if provider then provider.icon else nil,
					value = binding.used,
					tone = "pinned" .. (if tone then "-" .. tone else ""),
					card = card,
				}
			end
		end
		return { text = if loading then "Reading quotas…" else "Pinned account has no reading", tone = "muted", card = card }
	end
	if loading then
		return { text = "Reading quotas…", tone = "muted", card = card }
	elseif #accounts == 0 then
		return { text = "No quota reading", tone = "muted", card = card }
	end
	local text, tone = `{found.ready} ready`, "calm"
	local first = found.stopping[1]
	if first then
		text ..= ` · {first.name} {left(first, now)} left`
		tone = "stopping"
	elseif found.ready == 0 and found.nextBack and found.nextBack.backAt then
		text ..= ` · {found.nextBack.name} back in {model.span(found.nextBack.backAt - now)}`
		tone = "empty"
	end
	if failure then
		text ..= " · old reading"
	end
	return { text = text, tone = tone, card = card }
end

function widget.rebuild()
	actionTargets = {}
	local now = os.time() * 1000
	local found = answer()
	local card: { WidgetCardRow } = {}
	headline(card, found, now)

	local shown = 0
	for _, group in GROUPS do
		local members: { Account } = {}
		for _, account in accounts do
			if group.states[account.state] then
				table.insert(members, account)
			end
		end
		table.sort(members, before)
		local headed = false
		for _, account in members do
			local block: { WidgetCardRow } = {}
			accountRows(block, account, now)
			-- Keep room for this group's heading, the overflow line and the foot.
			if #card + #block + (if headed then 0 else 1) + 2 > MAX_CARD_ROWS then
				break
			end
			if not headed then
				headed = true
				table.insert(card, { id = group.id, heading = true, text = group.title })
			end
			table.move(block, 1, #block, #card + 1, card)
			shown += 1
		end
	end
	local hidden = #accounts - shown
	if hidden > 0 then
		table.insert(card, { id = "more", text = `{hidden} more {if hidden == 1 then "account" else "accounts"} not shown`, tone = "muted" })
	end
	foot(card, now)
	view = barView(found, now, card)
end

local function onAction(event: WidgetActionEvent): boolean
	if event.widget ~= WIDGET_ID then
		return false
	end
	local target = actionTargets[event.row]
	if not target or target.act ~= event.act then
		return false
	end
	if event.act == "open" then
		openId = if openId == target.account then nil else target.account
	else
		if not readPin() then
			return false
		end
		local key: string? = nil
		for _, account in accounts do
			if account.id == target.account then
				key = account.key
			end
		end
		if not key then
			return false
		end
		-- If the persisted pin changed, don't clear another account's pin.
		if event.act == "pin" or key == pinnedKey then
			local value = if event.act == "pin" then key else nil
			if not pcall(tern.kv.set, PIN_STORE_KEY, value) then
				tern.log.warn("Could not save the OMP quota pin.")
				return false
			end
			pinnedKey = value
		end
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
		description = "Accounts with room and the first to run out, or the pinned account",
		icon = "gauge",
		styles = { "bar", "text" },
		render = function()
			return view
		end,
	})
end

-- A failed fetch (`rows` nil) keeps the last good reading and says how old it is.
function widget.update(rows: { any }?, reason: string?, out: { SignedOut }?)
	local now = os.time() * 1000
	loading = false
	if rows then
		failure = nil
		fetchedAt = now
		accounts = model.accounts(rows, now)
		signedOut = out or {}
	else
		failure = reason or "OMP usage failed."
	end
	readPin()
	widget.rebuild()
end

return widget
