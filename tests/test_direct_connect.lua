--- Direct connect against the server: the network report after RTT connects, withdrawn when turned off.
--- Mirrors C# TestDirectConnectReport. Skipped where the server sends no stun section.
--- The handshake and mesh are covered offline: luajit tests/direct/run.lua
local TestUtils = require("tests.shared")

return TestUtils.buildRunner("DirectConnect", nil, function(client)
	local relay = client.relay
	local probe = client.directProbe

	local function settled(get, seconds)
		local ok = pcall(TestUtils.waitFor, "settled", function()
			local s = get()
			return s == "Accepted" or s == "Failed"
		end, seconds)
		return ok
	end

	return {
		{
			name = "ReportAfterRttConnectsAndWithdrawWhenTurnedOff",
			fn = function()
				relay:enableDirectConnect(true)
				assert(relay:isDirectConnectEnabled(), "enabled")
				local s, r = TestUtils.await("EnableRTT", function(cb)
					client.rttService:enableRTT(function(m)
						cb(true, m)
					end, function(e)
						cb(false, e)
					end)
				end)
				assert(s, "EnableRTT failed: " .. tostring(r))
				if not probe.stunSectionReceived then
					relay:enableDirectConnect(false)
					client.rttService:disableRTT()
					TestUtils.skip("the server sent no stun section: no STUN service here, or the app's plan has no direct connect")
				end
				assert(probe.state ~= "None", "the server sent a stun section but no test started")
				assert(settled(function() return probe.state end, 10), "the report was not settled; state " .. probe.state)
				assert(probe.state == "Accepted", "state " .. probe.state)
				print(string.format("    Network test: %s, UDP %s (%s)", probe.lastReport.mapping, tostring(probe.lastReport.udp), tostring(probe.lastReport.detail)))

				relay:enableDirectConnect(false)
				assert(not relay:isDirectConnectEnabled())
				assert(probe.state == "None" and probe.lastReport == nil)
				assert(probe.withdrawalState == "Sent", "turning it off sends a withdrawal")
				assert(settled(function() return probe.withdrawalState end, 5))
				assert(probe.withdrawalState == "Accepted", "withdrawal " .. probe.withdrawalState)
				client.rttService:disableRTT()
			end,
		},
	}
end)
