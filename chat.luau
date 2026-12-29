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

-- Every window gets the same bar, and Tern tells what the first one shows. So a
-- second window, or none that looks at this host, leaves no chat to follow.
local function followable(clients: { any }): boolean
	local away: { [number]: boolean } = {}
	local here, other = false, false
	for _, client in ipairs(clients) do
		if client.kind == "cli" then
			continue
		elseif elsewhere[client.conn] then
			away[client.conn] = true
		elseif type(client.window) == "string" and client.window ~= "" then
			other = true
		else
			here = true
		end
	end
	elsewhere = away
	return not other and (here or next(away) == nil)
end

local function onScreen(stdout: string): number?
	local decoded, state = pcall(tern.json.decode, stdout)
	if not decoded or type(state) ~= "table" or type(state.sessions) ~= "table" then
		return nil
	elseif not followable(if type(state.clients) == "table" then state.clients else {}) then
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

-- Window `client` says whether the pane it shows is one of this host.
function chat.attend(client: number?, here: boolean)
	if client then
		elsewhere[client] = if here then nil else true
	end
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
	local started = pcall(tern.process.run, { "sh", "shown.sh", folder() :: string }, { timeout_ms = 5000 }, function(exit)
		looking = false
		pane = if exit.status == 0 then onScreen(exit.stdout) else nil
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
