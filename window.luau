--!strict
-- Tells every host whether the pane that came on screen is one of its own, so
-- that the others stop showing the chat they had there. The pane's id would not
-- help them: ids differ between a window and a host.
tern.on("focus", function(event, cx)
	for _, host in cx.hosts:list() do
		if host.state == "connected" then
			local here = table.find(host.panes, event.pane) ~= nil
			-- A host without this plugin does not answer, which is no news to anyone.
			cx.hosts:send(host.id, { op = "focus", here = here }, { timeout_ms = 5000 }):next(function() end)
		end
	end
end)
