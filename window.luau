--!strict
-- Tells every host whether the pane on screen is one of its own, so that the
-- others stop showing the chat they had there. The pane's id would not help them:
-- ids differ between a window and a host.

-- Said again this often: a host that reloaded, or that the window connected to
-- again, has not heard it.
local AGAIN_MS = 5000

local function tell(cx, pane: number?, moved: boolean)
	for _, host in cx.hosts:list() do
		if host.state == "connected" then
			local here = pane ~= nil and table.find(host.panes, pane) ~= nil
			-- A host without this plugin does not answer, which is no news to anyone.
			cx.hosts:send(host.id, { op = "focus", here = here, moved = moved }, { timeout_ms = 5000 }):next(function() end)
		end
	end
end

tern.on("focus", function(event, cx)
	tell(cx, event.pane, true)
end)

local function again()
	tern.timer(AGAIN_MS, function(cx)
		again()
		tell(cx, cx.session:focused(), false)
	end)
end
again()
