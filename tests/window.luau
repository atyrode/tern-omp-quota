-- Run by tests/unit.sh after the stand-in host and the real window half.
local sent = {}
local focused = 20
local cx = {
	session = { focused = function() return focused end },
	hosts = {
		list = function()
			return {
				{ id = 0, state = "connected", panes = { 10, 11 } },
				{ id = 1, state = "connected", panes = { 20 } },
				{ id = 2, state = "reconnecting", panes = { 30 } },
			}
		end,
		send = function(_, host, data)
			table.insert(sent, `{host}:{data.op},{data.here},{data.moved}`)
			return { next = function() end }
		end,
	},
}
local function same(expected, what)
	local got = table.concat(sent, " ")
	assert(got == expected, `{what}: expected {expected}, got {got}`)
	table.clear(sent)
end

handlers.focus({ pane = 20 }, cx)
same("0:focus,false,true 1:focus,true,true", "every connected host hears whose pane it is")

table.remove(later, 1)(cx)
same("0:focus,false,false 1:focus,true,false", "said again, as no move")
focused = nil
table.remove(later, 1)(cx)
same("0:focus,false,false 1:focus,false,false", "nothing on screen, and it goes on")
print("window: ok")
