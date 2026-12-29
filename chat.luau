--!strict
-- Which account the OMP chat on screen uses. Tern tells which pane that is; the
-- chat itself notes which login answered it last, in a file named after its pane.
local chat = {}

export type Login = { provider: string, credentialId: number }

local NOTE_BYTES = 4096

local pane: number? = nil
local login: Login? = nil
local looking, lookAgain = false, false
-- The windows, by their connection's number, that show a pane of another host.
local elsewhere: { [number]: boolean } = {}
-- The key of the window that Tern is asked about; the first one's is empty.
local window = ""

local function folder(): string?
	local state = tern.getenv("XDG_STATE_HOME")
	if not state or state == "" then
		local home = tern.getenv("HOME")
		if not home then
			return nil
		end
		state = home .. "/.local/state"
	end
	return state .. "/omp-quota/panes"
end

local function readNote(): Login?
	local notes = folder()
	if not notes or not pane then
		return nil
	end
	local path = string.format("%s/%d.json", notes, pane)
	if not tern.fs.exists(path) then
		return nil
	end
	-- It can be replaced or taken away meanwhile.
	local read, text = pcall(tern.fs.read, path, NOTE_BYTES)
	local decoded, note = pcall(tern.json.decode, if read then text else "")
	if not decoded or type(note) ~= "table" or type(note.provider) ~= "string" then
		return nil
	end
	local id = note.credentialId
	if type(id) ~= "number" or id < 1 or id % 1 ~= 0 then
		return nil
	end
	return { provider = note.provider, credentialId = id }
end

-- Reads the note of the pane on screen again; `changed` hears another login.
function chat.reread(changed: (login: Login?) -> ())
	local before, now = login, readNote()
	login = now
	if (before and before.provider) ~= (now and now.provider)
		or (before and before.credentialId) ~= (now and now.credentialId)
	then
		changed(now)
	end
end

local function noted(): boolean
	local notes = folder()
	if not notes or not tern.fs.exists(notes) then
		return false
	end
	local listed, names = pcall(tern.fs.list, notes)
	return listed and #names > 0
end

-- The key of the window whose chat to follow. Every window gets the same bar, so
-- there is none while several are open, or while one shows another host.
local function windowToFollow(clients: { any }): string?
	local away: { [number]: boolean } = {}
	local only: string? = nil
	local one = true
	for _, client in ipairs(clients) do
		local key = if type(client.window) == "string" then client.window else ""
		-- The Mac's quick terminal stays connected while hidden, and has no bar.
		if client.kind == "cli" or key == "quick" then
			continue
		end
		if elsewhere[client.conn] then
			away[client.conn] = true
			one = false
		end
		if only and only ~= key then
			one = false
		end
		only = key
	end
	elsewhere = away
	return if one then only or "" else nil
end

local function onScreen(stdout: string): number?
	local decoded, state = pcall(tern.json.decode, stdout)
	if not decoded or type(state) ~= "table" or type(state.sessions) ~= "table" then
		return nil
	end
	local key = windowToFollow(if type(state.clients) == "table" then state.clients else {})
	if not key then
		return nil
	elseif key ~= window then
		-- This answer was about another window.
		window, lookAgain = key, true
		return nil
	end
	for _, session in ipairs(state.sessions) do
		for _, tab in ipairs(if session.shown and type(session.tabs) == "table" then session.tabs else {}) do
			for _, block in ipairs(if tab.shown and type(tab.blocks) == "table" then tab.blocks else {}) do
				if block.focused and type(block.id) == "number" then
					return block.id
				end
			end
		end
	end
	return nil
end

-- Window `client` says whether the pane it shows is one of this host. Returns
-- whether that is news.
function chat.attend(client: number?, here: boolean): boolean
	if not client or (elsewhere[client] == nil) == here then
		return false
	end
	elsewhere[client] = if here then nil else true
	return true
end

-- Asks Tern which pane is on screen, then reads its note. Asking takes a tenth of
-- a second of work, so it is spared where no chat leaves notes.
function chat.look(changed: (login: Login?) -> ())
	if looking then
		lookAgain = true
		return
	elseif not noted() then
		pane = nil
		chat.reread(changed)
		return
	end
	looking = true
	local started = pcall(tern.process.run, { "sh", "shown.sh", folder() :: string, window }, { timeout_ms = 5000 }, function(exit)
		looking = false
		if exit.status == 0 then
			pane = onScreen(exit.stdout)
		else
			-- Its window may be gone.
			pane, window = nil, ""
		end
		chat.reread(changed)
		if lookAgain then
			lookAgain = false
			chat.look(changed)
		end
	end)
	if not started then
		looking = false
		pane = nil
		chat.reread(changed)
	end
end

return chat
