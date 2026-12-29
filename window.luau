--!strict
-- Tells the host of the pane that came on screen to look which one it is. The
-- pane's id would not help there: ids differ between a window and a host.
tern.on("focus", function(_event, cx)
	-- A host without this plugin does not answer, which is no news to anyone.
	cx.hosts:send(nil, { op = "focus" }, { timeout_ms = 5000 }):next(function() end)
end)
