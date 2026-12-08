-- C# TestRelayRoomReady.
return function(T)
	local Relay = require("braincloud.services.relay")
	local CT = Relay.ConnectionType
	local RELAY = [[{"service":"lobby","operation":"ROOM_READY","data":{"lobbyId":"23823:relayLobby:7","passcode":"pc1",
		"connectData":{"address":"16.55.84.249","ports":{"ws":9001,"tcp":9000,"udp":9002},"secureUrl":"wss://node-1.hosted.example.com/9001"}}}]]
	local RELAY_NO_SECURE = [[{"operation":"ROOM_READY","data":{"lobbyId":"23823:relayLobby:7","passcode":"pc1",
		"connectData":{"address":"16.55.84.249","ports":{"ws":9001,"tcp":9000,"udp":9002}}}}]]
	local EDGEGAP = [[{"operation":"ROOM_READY","data":{"lobbyId":"l2","passcode":"pc2","connectData":{"address":"203.0.113.5","ports":{"udp":31001,"ws":31002,"wss":31003}}}}]]
	local GAMELIFT = [[{"operation":"ROOM_READY","data":{"lobbyId":"l3","passcode":"pc3","connectData":{"address":"198.51.100.7","ports":{"gamelift":7777}}}}]]
	local I3D = [[{"operation":"ROOM_READY","data":{"lobbyId":"l4","passcode":"pc4","connectData":{"address":"198.51.100.8","ports":{"i3d":8888}}}}]]
	local DIRECT = [[{"operation":"ROOM_READY","data":{"lobbyId":"l5","passcode":"","connectData":{"type":"direct","peers":[{"cxId":"a","netId":0},{"cxId":"b","netId":1}]}}}]]
	local DIRECT_NO_LOBBY = [[{"operation":"ROOM_READY","data":{"passcode":"","connectData":{"type":"direct","peers":[]}}}]]
	local resolve = Relay.resolveRoomReady

	local function contains(err, s)
		T.ok(type(err) == "string" and err:find(s, 1, true), "expected '" .. s .. "' in " .. tostring(err))
	end

	T.test("RoomReady.RelayServer_UsesThePortForThePreferredType", function()
		for t, port in pairs({ [CT.UDP] = 9002, [CT.TCP] = 9000, [CT.WEBSOCKET] = 9001 }) do
			local ct, o = resolve(t, false, RELAY)
			T.eq(ct, t)
			T.eq(o.host, "16.55.84.249")
			T.eq(o.port, port)
			T.ok(not o.ssl)
			T.eq(o.passcode, "pc1")
			T.eq(o.lobbyId, "23823:relayLobby:7")
		end
	end)

	T.test("RoomReady.SecureWebSocket", function()
		local ct, o = resolve(CT.WEBSOCKET, true, RELAY)
		T.eq(ct, CT.WEBSOCKET)
		T.eq(o.ssl, true)
		T.eq(o.host, "wss://node-1.hosted.example.com/9001")
		T.eq(o.port, 0)
		local wssOnly = [[{"operation":"ROOM_READY","data":{"lobbyId":"l6","passcode":"pc6","connectData":{"secureUrl":"wss://x/9001"}}}]]
		ct, o = resolve(CT.WEBSOCKET, true, wssOnly)
		T.eq(o.host, "wss://x/9001")
		contains(select(3, resolve(CT.UDP, false, wssOnly)), "no address or ports")
		ct, o = resolve(CT.UDP, true, RELAY)
		T.ok(not o.ssl, "ssl is ignored for UDP")
		contains(select(3, resolve(CT.WEBSOCKET, true, RELAY_NO_SECURE)), "secure WebSocket")
	end)

	T.test("RoomReady.Edgegap", function()
		local _, o = resolve(CT.UDP, false, EDGEGAP)
		T.eq(o.port, 31001)
		contains(select(3, resolve(CT.WEBSOCKET, true, EDGEGAP)), "secure WebSocket")
		local err = select(3, resolve(CT.TCP, false, EDGEGAP))
		contains(err, "no tcp port")
		contains(err, "udp")
	end)

	T.test("RoomReady.GameLiftAndI3d_UseTheirOnePortOverWebSocket", function()
		for _, c in ipairs({ { GAMELIFT, "198.51.100.7", 7777, "pc3" }, { I3D, "198.51.100.8", 8888, "pc4" } }) do
			local ct, o = resolve(CT.UDP, false, c[1])
			T.eq(ct, CT.WEBSOCKET)
			T.eq(o.host, c[2])
			T.eq(o.port, c[3])
			T.eq(o.passcode, c[4])
			contains(select(3, resolve(CT.WEBSOCKET, true, c[1])), "secure WebSocket")
		end
	end)

	T.test("RoomReady.DirectRoom_ConnectsDirectly_WithTheLobbyIdAlone", function()
		for _, t in ipairs({ CT.UDP, CT.WEBSOCKET, CT.TCP }) do
			for _, ssl in ipairs({ false, true }) do
				local ct, o = resolve(t, ssl, DIRECT)
				T.eq(ct, CT.DIRECT)
				T.eq(o.lobbyId, "l5")
				T.eq(o.host, nil)
			end
		end
		contains(select(3, resolve(CT.UDP, false, DIRECT_NO_LOBBY)), "no lobbyId")
	end)

	T.test("RoomReady.DataObjectAlone_AndDecodedTables", function()
		local json = require("braincloud.lib.json")
		local _, o = resolve(CT.UDP, false, json.decode(RELAY).data)
		T.eq(o.port, 9002)
		_, o = resolve(CT.UDP, false, json.decode(RELAY))
		T.eq(o.passcode, "pc1")
	end)

	T.test("RoomReady.RefusesBadInput", function()
		contains(select(3, resolve(CT.UDP, false, (RELAY:gsub('"passcode":"pc1",', "")))), "no passcode")
		contains(select(3, resolve(CT.UDP, false, (RELAY:gsub('"lobbyId":"23823:relayLobby:7",', "")))), "no lobbyId")
		contains(select(3, resolve(CT.UDP, false, (RELAY:gsub("ROOM_READY", "ROOM_ASSIGNED")))), "not ROOM_ASSIGNED")
		contains(select(3, resolve(CT.UDP, false, nil)), "not a JSON object")
		contains(select(3, resolve(CT.UDP, false, "not json")), "not a JSON object")
		contains(select(3, resolve(CT.UDP, false, [[{"operation":"ROOM_READY","data":{}}]])), "no connectData")
		contains(select(3, resolve(CT.INVALID, false, RELAY)), "WEBSOCKET, TCP or UDP")
	end)

	T.test("RoomReady.ConnectFromRoomReady_ReportsAnUnusableEvent_AndTryGetDoesNotConnect", function()
		local relay = Relay.new({ debugLog = function() end })
		for _, j in ipairs({ "not json", "[1, 2]", DIRECT_NO_LOBBY }) do
			local msg, status, reason
			relay:connectFromRoomReady(CT.UDP, false, j, nil, function(m, s, r)
				msg, status, reason = m, s, r
			end)
			T.eq(status, 403, j)
			T.eq(reason, 90300, j)
			contains(msg, "cannot connect from ROOM_READY")
		end
		local ok, ct, o, err = relay:tryGetConnectOptionsFromRoomReady(CT.TCP, false, RELAY)
		T.ok(ok)
		T.eq(ct, CT.TCP)
		T.eq(o.port, 9000)
		T.eq(err, nil)
		ok, _, _, err = relay:tryGetConnectOptionsFromRoomReady(CT.UDP, true, GAMELIFT)
		T.ok(not ok)
		contains(err, "secure WebSocket")
	end)
end
