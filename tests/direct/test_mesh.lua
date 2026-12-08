-- Two players on loopback, driven by fake lobby events: the handshake (C# TestDirectConnector) then the
-- mesh through RelayComms (C# TestDirectMesh): connect, data both ways, END_MATCH, fallback and resume.
return function(T)
	local Connector = require("braincloud.direct.connector")
	local NatProbe = require("braincloud.direct.nat_probe")
	local RelayComms = require("braincloud.relay_comms")
	local Crypto = require("braincloud.direct.crypto")
	local base64 = require("braincloud.lib.base64")
	local socket = require("braincloud.platform.core").socket

	local LOBBY = "23823:CursorPartyV2:42"

	local function newPlayer(cxId)
		local p = { cxId = cxId, calls = {}, system = {}, relay = {}, errors = {} }
		local client = {
			debug = os.getenv("BC_TEST_DEBUG") == "1",
			isAuthenticated = function() return true end,
			isKillswitchEngaged = function() return false end,
			getBrainCloudClientVersion = function() return "6.1.1" end,
			rttService = { getRTTConnectionId = function() return cxId end },
			sendRequest = function(_, service, op, data, cb)
				p.calls[#p.calls + 1] = { service = service, op = op, data = data, cb = cb }
			end,
		}
		client.directProbe = NatProbe.new(client)
		client.directProbe.enabled = true -- set directly: no RTT connection or STUN here
		client.directConnector = Connector.new(client, client.directProbe)
		client.directConnector.localAddressesForTests = function()
			return { "127.0.0.1" }
		end
		client.brainCloudRelayComms = RelayComms.new(client)
		local relay = client.brainCloudRelayComms
		relay:registerSystemCallback(function(msg)
			p.system[#p.system + 1] = msg
		end)
		relay:registerRelayCallback(function(netId, data)
			p.relay[#p.relay + 1] = { netId = netId, data = data }
		end)
		p.client, p.connector, p.relay_ = client, client.directConnector, relay
		return p
	end

	local function find(list, pred)
		for i, v in ipairs(list) do
			if pred(v) then
				return v, i
			end
		end
	end

	local function calls(p, op)
		local out = {}
		for _, c in ipairs(p.calls) do
			if c.op == op then
				out[#out + 1] = c
			end
		end
		return out
	end

	local function pump(players, until_, seconds)
		local deadline = socket.gettime() + (seconds or 5)
		while socket.gettime() < deadline do
			for _, p in ipairs(players) do
				p.connector:update()
				p.relay_:update(socket.gettime())
			end
			if until_ and until_() then
				return true
			end
			socket.sleep(0.002)
		end
		return until_ == nil
	end

	local function lobbyEvent(p, op, data)
		return p.connector:filterEvent({ service = "lobby", operation = op, data = data })
	end

	-- DIRECT_CONNECT to every player, then each one's candidates to the others, until all are reached
	local function handshake(players, opts)
		opts = opts or {}
		local keys = {}
		local function pairKey(a, b)
			local k = math.min(a, b) .. "-" .. math.max(a, b)
			keys[k] = keys[k] or base64.encode(Crypto.randomBytes(16))
			return keys[k]
		end
		local events = {}
		for i, p in ipairs(players) do
			local peers = {}
			for j, q in ipairs(players) do
				if j ~= i then
					peers[#peers + 1] = { cxId = q.cxId, netId = j - 1, pairKey = pairKey(i - 1, j - 1) }
				end
			end
			local data = { lobbyId = LOBBY, ownerCxId = players[1].cxId, cipher = opts.cipher or "hmac-sha256", timeoutSecs = 10, netId = i - 1, peers = peers }
			events[i] = data
			T.ok(not lobbyEvent(p, "DIRECT_CONNECT", data), "DIRECT_CONNECT reaches the game")
			for _, peer in ipairs(data.peers) do
				T.eq(peer.pairKey, nil, "the game never sees pair keys")
			end
		end
		local relayed = {}
		pump(players, function()
			for i, p in ipairs(players) do
				local sent = calls(p, "SEND_DIRECT_CONNECT_CANDIDATES")[1]
				if sent and not relayed[i] then
					relayed[i] = true
					for j, q in ipairs(players) do
						if j ~= i then
							local swallowed = lobbyEvent(q, "DIRECT_CONNECT_CANDIDATES",
								{ lobbyId = LOBBY, cxId = p.cxId, candidates = sent.data.candidates })
							T.ok(swallowed, "other players' addresses never reach the game")
						end
					end
				end
			end
			for _, p in ipairs(players) do
				if #calls(p, "DIRECT_CONNECT_RESULT") == 0 then
					return false
				end
			end
			return true
		end, 5)
	end

	local function roomReady(players)
		for _, p in ipairs(players) do
			lobbyEvent(p, "ROOM_READY", { lobbyId = LOBBY, connectData = { type = "direct", keepAliveRateSecs = 0 } })
		end
	end

	local function connectAll(players)
		for _, p in ipairs(players) do
			p.connected = false
			p.relay_:connect("direct", { lobbyId = LOBBY }, function()
				p.connected = true
			end, function(e)
				p.errors[#p.errors + 1] = e
			end)
		end
		return pump(players, function()
			for _, p in ipairs(players) do
				if not p.connected or not p.relay_:isConnected() then
					return false
				end
			end
			-- Every player has heard from every other
			for _, p in ipairs(players) do
				local n = 0
				for _, m in ipairs(p.system) do
					if m.op == "CONNECT" and m.cxId ~= p.cxId then
						n = n + 1
					end
				end
				if n < #players - 1 then
					return false
				end
			end
			return true
		end, 5)
	end

	T.test("Mesh.TwoPlayers_PairReportAndPlay_OverDirect", function()
		local a, b = newPlayer("23823:profA:1"), newPlayer("23823:profB:2")
		handshake({ a, b })
		for _, p in ipairs({ a, b }) do
			local r = calls(p, "DIRECT_CONNECT_RESULT")[1]
			T.eq(r.data.lobbyId, LOBBY)
			local other = p == a and b or a
			T.eq(r.data.peers[other.cxId], true, "reached")
			T.eq(p.connector.state, "Connected")
			local cand = calls(p, "SEND_DIRECT_CONNECT_CANDIDATES")[1].data.candidates
			T.eq(cand[1].type, "host")
			T.eq(cand[1].ip, "127.0.0.1")
		end
		-- Not before ROOM_READY: a member may not yet have reached every other
		T.eq(a.connector:takeConnection(LOBBY), nil)
		roomReady({ a, b })
		T.ok(connectAll({ a, b }), "both connect directly")
		T.ok(a.relay_:isDirect() and b.relay_:isDirect())
		T.eq(a.relay_:getConnectionType(), "direct")
		T.eq(a.relay_:getNetId(), 0)
		T.eq(b.relay_:getNetId(), 1)
		T.eq(b.relay_:getOwnerCxId(), a.cxId)
		T.eq(b.relay_:getOwnerProfileId(), "profA")
		T.eq(a.relay_:getNetIdForProfileId("profB"), 1)

		-- Data both ways, reliable ordered on every channel, as SendToAll would send it
		for ch = 0, 3 do
			a.relay_:sendRelay("a" .. ch, 2 ^ 1, true, true, ch)
			b.relay_:sendRelay("b" .. ch, 2 ^ 0, true, true, ch)
		end
		a.relay_:sendRelay("unreliable", 2 ^ 1, false, false, 2)
		-- The sender's own bit set: echoed, as the relay does
		a.relay_:sendRelay("echo", 2 ^ 0 + 2 ^ 1, true, false, 0)
		pump({ a, b }, function()
			return #b.relay >= 6 and #a.relay >= 5
		end)
		T.ok(find(b.relay, function(r) return r.data == "a3" and r.netId == 0 end), "b got a's data")
		T.ok(find(a.relay, function(r) return r.data == "b0" and r.netId == 1 end), "a got b's data")
		T.ok(find(a.relay, function(r) return r.data == "echo" and r.netId == 0 end), "echo")
		T.ok(find(b.relay, function(r) return r.data == "unreliable" end))
		pump({ a, b }, nil, 1.2)
		T.ok(a.relay_:getPing() < 999, "ping measured: " .. a.relay_:getPing())

		-- Only the owner ends the match; both see END_MATCH
		b.relay_:endMatch({ op = "END_MATCH", by = "b" })
		a.relay_:endMatch({ op = "END_MATCH", lobbyId = LOBBY })
		pump({ a, b }, function()
			return find(b.system, function(m) return m.op == "END_MATCH" end) ~= nil
		end)
		local em = find(b.system, function(m) return m.op == "END_MATCH" end)
		T.ok(em, "b got END_MATCH")
		T.eq(em.data.lobbyId, LOBBY)
		T.ok(find(a.system, function(m) return m.op == "END_MATCH" end), "a raised END_MATCH locally")
		T.ok(not find(a.system, function(m) return m.op == "END_MATCH" and m.data.by == "b" end), "b's was ignored")
		T.ok(not a.relay_:isConnected() and not b.relay_:isConnected())
		T.eq(#a.errors + #b.errors, 0, "no failure callback after END_MATCH")
		T.eq(a.relay_:resumeDirect(), false, "nothing to resume after the match")
	end)

	T.test("Mesh.UnusableAttempt_ReportsEveryPeerNotReached_AndConnectFails", function()
		local a, b = newPlayer("23823:profA:1"), newPlayer("23823:profB:2")
		handshake({ a, b }, { cipher = "aes-128-gcm" })
		for _, p in ipairs({ a, b }) do
			local r = calls(p, "DIRECT_CONNECT_RESULT")[1]
			local other = p == a and b or a
			T.eq(r.data.peers[other.cxId], false)
			T.eq(p.connector.state, "Failed")
		end
		roomReady({ a, b })
		a.relay_:connect("direct", { lobbyId = LOBBY }, nil, function(e)
			a.errors[#a.errors + 1] = e
		end)
		pump({ a }, function() return #a.errors > 0 end, 1)
		T.ok(a.errors[1] and a.errors[1]:find("no direct connection"), tostring(a.errors[1]))
	end)

	T.test("Mesh.DirectConnectFailed_FromBrainCloud_EndsTheAttempt", function()
		local a = newPlayer("23823:profA:1")
		lobbyEvent(a, "DIRECT_CONNECT", { lobbyId = LOBBY, ownerCxId = a.cxId, cipher = "hmac-sha256", timeoutSecs = 10, netId = 0,
			peers = { { cxId = "23823:profB:2", netId = 1, pairKey = base64.encode(Crypto.randomBytes(16)) } } })
		pump({ a }, function() return a.connector.state == "Punching" end, 1)
		T.ok(not lobbyEvent(a, "DIRECT_CONNECT_FAILED", { lobbyId = LOBBY, reason = "timeout" }))
		T.eq(a.connector.state, "Failed")
		T.eq(a.connector.udp, nil, "socket closed")
	end)

	T.test("Mesh.CandidatesBeforeDirectConnect_AreKept", function()
		local a, b = newPlayer("23823:profA:1"), newPlayer("23823:profB:2")
		-- b's addresses overtake a's DIRECT_CONNECT
		local key = base64.encode(Crypto.randomBytes(16))
		lobbyEvent(b, "DIRECT_CONNECT", { lobbyId = LOBBY, ownerCxId = a.cxId, cipher = "hmac-sha256", timeoutSecs = 10, netId = 1,
			peers = { { cxId = a.cxId, netId = 0, pairKey = key } } })
		pump({ b }, function() return #calls(b, "SEND_DIRECT_CONNECT_CANDIDATES") > 0 end, 1)
		T.ok(lobbyEvent(a, "DIRECT_CONNECT_CANDIDATES", { lobbyId = LOBBY, cxId = b.cxId, candidates = calls(b, "SEND_DIRECT_CONNECT_CANDIDATES")[1].data.candidates }))
		lobbyEvent(a, "DIRECT_CONNECT", { lobbyId = LOBBY, ownerCxId = a.cxId, cipher = "hmac-sha256", timeoutSecs = 10, netId = 0,
			peers = { { cxId = b.cxId, netId = 1, pairKey = key } } })
		pump({ a, b }, function() return #calls(a, "SEND_DIRECT_CONNECT_CANDIDATES") > 0 end, 1)
		lobbyEvent(b, "DIRECT_CONNECT_CANDIDATES", { lobbyId = LOBBY, cxId = a.cxId, candidates = calls(a, "SEND_DIRECT_CONNECT_CANDIDATES")[1].data.candidates })
		pump({ a, b }, function() return a.connector.state == "Connected" and b.connector.state == "Connected" end, 3)
		T.eq(a.connector.state, "Connected")
		T.eq(b.connector.state, "Connected")
	end)

	T.test("Mesh.ThreePlayers_LeaveAndRejoinWithin60s_AndOwnerMigrates", function()
		local a, b, c = newPlayer("23823:profA:1"), newPlayer("23823:profB:2"), newPlayer("23823:profC:3")
		local all = { a, b, c }
		handshake(all)
		roomReady(all)
		T.ok(connectAll(all), "three connect")

		-- The owner leaves: the others elect net id 1
		a.relay_:disconnect()
		pump({ b, c }, function()
			return find(c.system, function(m) return m.op == "MIGRATE_OWNER" end) ~= nil
		end, 2)
		T.ok(find(b.system, function(m) return m.op == "DISCONNECT" and m.cxId == a.cxId end), "b saw a leave")
		T.eq(c.relay_:getOwnerCxId(), b.cxId)
		T.eq(a.relay_:getResumableDirectLobbyId(), LOBBY, "a's seat is kept")

		-- a comes back to the same lobby with the kept keys
		a.system = {}
		a.connected = false
		a.relay_:connect("direct", { lobbyId = LOBBY }, function() a.connected = true end)
		T.ok(pump(all, function()
			return a.connected and find(b.system, function(m) return m.op == "CONNECT" and m.cxId == a.cxId end) ~= nil
				and find(a.system, function(m) return m.op == "CONNECT" and m.cxId == c.cxId end) ~= nil
		end, 3), "a resumed")
		-- A returning player doesn't take ownership back
		pump(all, function() return a.relay_:getOwnerCxId() == b.cxId end, 2)
		T.eq(a.relay_:getOwnerCxId(), b.cxId)
		a.relay_:sendRelay("back", 2 ^ 2, true, true, 0)
		pump(all, function() return find(c.relay, function(r) return r.data == "back" end) ~= nil end, 2)
		T.ok(find(c.relay, function(r) return r.data == "back" and r.netId == 0 end))
		for _, p in ipairs(all) do
			p.relay_:disconnect()
		end
	end)

	T.test("Mesh.QuietPeer_RecoversWithResumeDirect", function()
		local a, b = newPlayer("23823:profA:1"), newPlayer("23823:profB:2")
		handshake({ a, b })
		roomReady({ a, b })
		T.ok(connectAll({ a, b }))
		T.eq(a.relay_:resumeDirect(), false, "nothing lost yet")
		-- b's path to a fails for a while
		local dropping = true
		b.relay_:getMesh().dropForTests = function()
			return dropping
		end
		a.relay_:setDirectStatusEnabled(true)
		pump({ a, b }, nil, 2.3)
		local quiet = a.relay_:buildDirectStatus().peers[1]
		T.eq(quiet.state, "quiet")
		T.ok(quiet.silentMs >= 2000)
		dropping = false
		a.system = {}
		T.eq(a.relay_:resumeDirect(), true)
		T.ok(pump({ a, b }, function()
			return find(a.system, function(m) return m.op == "CONNECT" and m.cxId == b.cxId end) ~= nil
		end, 3), "b connected again")
		b.relay_:sendRelay("after", 2 ^ 0, true, true, 0)
		pump({ a, b }, function() return find(a.relay, function(r) return r.data == "after" end) ~= nil end, 2)
		T.ok(find(a.relay, function(r) return r.data == "after" end), "data flows after the resume")
		a.relay_:disconnect()
		b.relay_:disconnect()
	end)

	T.test("Mesh.DirectStatus_ReportsStagesAndPeers_WithoutAddresses", function()
		local a, b = newPlayer("23823:profA:1"), newPlayer("23823:profB:2")
		a.relay_:setDirectStatusEnabled(true)
		handshake({ a, b })
		roomReady({ a, b })
		connectAll({ a, b })
		pump({ a, b }, nil, 0.3)
		local json = require("braincloud.lib.json")
		local stages = {}
		for _, m in ipairs(a.system) do
			if m.op == "DIRECT_STATUS" then
				stages[m.stage] = true
				T.ok(not json.encode(m):find("127.0.0.1", 1, true), "no addresses")
			end
		end
		T.ok(stages.Punching or stages.Gathering, "attempt stages")
		T.ok(stages.Connected, "connected stage")
		local last
		for _, m in ipairs(a.system) do
			if m.op == "DIRECT_STATUS" then
				last = m
			end
		end
		T.eq(last.peers[1].profileId, "profB")
		T.eq(last.peers[1].state, "connected")
		T.eq(find(b.system, function(m) return m.op == "DIRECT_STATUS" end), nil, "off by default")
		a.relay_:disconnect()
		b.relay_:disconnect()
	end)
end
