-- Run by tests/unit.sh after the stand-in host and the real quota and chat.
local NOTES = "/h/.local/state/omp-quota/panes"
env.HOME = "/h"

local function same(actual, expected, what)
	assert(actual == expected, `{what}: expected {expected}, got {actual}`)
end
local function json(value)
	table.insert(payloads, value)
	return "payload " .. #payloads
end
local function note(pane, value)
	files[`{NOTES}/{pane}.json`] = value and (type(value) == "string" and value or json(value))
	files[NOTES] = files[NOTES] or {}
	table.insert(files[NOTES], pane .. ".json")
end
local heard = {}
local function changed(login)
	table.insert(heard, if login then `{login.provider}/{login.credentialId}` else "none")
end
local function news()
	local text = table.concat(heard, " ")
	table.clear(heard)
	return text
end
-- Tern's answer: `pane` is on screen, 8 is focused in a tab that is not.
local function screen(pane, exit, clients, key)
	local call = table.remove(calls, 1)
	same(table.concat(call.argv, " "), `sh shown.sh {NOTES} {key or ""}`, "command")
	call.done(exit or { status = 0, stderr = "", timed_out = false, stdout = json({ clients = clients, sessions = {
		{ shown = false, tabs = { { shown = true, blocks = { { id = 8, focused = true } } } } },
		{ shown = true, tabs = {
			{ shown = false, blocks = { { id = 8, focused = true } } },
			{ shown = true, blocks = { { id = 6, focused = false }, pane and { id = pane, focused = true } or nil } },
		} },
	} }) })
end

chat.look(changed)
same(#calls .. news(), "0", "Tern is not asked where no chat leaves notes")

note(8, { provider = "anthropic", credentialId = 8 })
note(10720238370823, { provider = "anthropic", credentialId = 3 })
chat.look(changed)
screen(10720238370823)
same(news(), "anthropic/3", "the login of the chat on screen, by its full pane number")
chat.look(changed)
screen(10720238370823)
same(news(), "", "nothing new")

note(10720238370823, { provider = "openai-codex", credentialId = 3 })
chat.reread(changed)
same(news(), "openai-codex/3", "the chat went on with another account")

-- Switching quickly: one question at a time, and the last pane counts.
chat.look(changed)
chat.look(changed)
chat.look(changed)
same(#calls, 1, "one question at a time")
screen(8)
same(#calls, 1, "asked once more")
screen(5)
same(news(), "anthropic/8 none", "ends on a pane without a chat")

-- Whatever goes wrong, nothing is shown rather than something wrong.
for _, bad in { "half a fi", { provider = "anthropic" }, { provider = 3, credentialId = 3 }, { provider = "anthropic", credentialId = 1.5 }, { provider = "anthropic", credentialId = 0 } } do
	note(8, { provider = "anthropic", credentialId = 8 })
	chat.look(changed)
	screen(8)
	note(8, bad)
	chat.reread(changed)
	same(news(), "anthropic/8 none", "a note that cannot be read")
end
note(8, { provider = "anthropic", credentialId = 8 })
chat.reread(changed)
chat.look(changed)
screen(nil, { status = 1, stdout = "", stderr = "", timed_out = false })
same(news(), "anthropic/8 none", "Tern does not answer")
chat.look(changed)
screen(nil)
same(news(), "", "nothing focused")

-- Tern tells what the first window shows, and every window gets the same bar.
local function seen(clients)
	chat.look(changed)
	screen(8, nil, clients)
	return news()
end
local first, script = { conn = 1, kind = "remote", window = "" }, { conn = 9, kind = "cli", window = "2" }
local second = { conn = 2, kind = "window", window = "2" }
same(seen({ first, script }), "anthropic/8", "one window, and a script that is none")
same(seen({ first, second }), "none", "a second window")
same(seen({ first }), "anthropic/8", "which closed again")
same(seen({ first, { conn = 5, kind = "window", window = "quick" } }), "", "the quick terminal has no bar")
same(chat.attend(1, true), false, "no news")
same(chat.attend(1, false), true, "news")
same(chat.attend(1, false), false, "told again")
same(seen({ first }), "none", "the window shows another host")
same(seen({ first, { conn = 3, kind = "remote", window = "" } }), "", "it would show the other window's chat")
chat.attend(1, true)
same(seen({ first }), "anthropic/8", "it came back")
chat.attend(1, false)
same(seen({ { conn = 4, kind = "remote", window = "" } }), "", "a new connection starts afresh")

-- The only window left need not be the first one.
same(seen({ second }), "none", "the answer was about the first window")
screen(8, nil, { second }, "2")
same(news(), "anthropic/8", "asked about the right one")
chat.look(changed)
screen(nil, { status = 1, stdout = "", stderr = "", timed_out = false }, nil, "2")
same(news(), "none", "that window closed")
same(seen({ first }), "anthropic/8", "back to the first")

-- The command cannot even start.
local run = tern.process.run
tern.process.run = function() error("no such program") end
chat.look(changed)
same(news(), "none", "a failed start forgets the chat")
tern.process.run = run
same(seen({ first }), "anthropic/8", "and the next look works")
print("chat: ok")
