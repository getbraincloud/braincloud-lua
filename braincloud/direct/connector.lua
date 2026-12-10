-- This player's part in a lobby's direct connect attempt, as the C# DirectConnector: gather addresses,
-- exchange them, punch every peer, report which were reached. Pumped from update(); no threads.

local ROOT = (...):match("^(.*)%.[^%.]+%.[^%.]+$")
local Platform = require(ROOT .. ".platform.core")
local Packet = require(ROOT .. ".direct.packet")
local Stun = require(ROOT .. ".direct.stun")
local base64 = require(ROOT .. ".lib.base64")
local json = require(ROOT .. ".lib.json")

local Connector = {}
Connector.__index = Connector

Connector.State = { NONE = "None", GATHERING = "Gathering", PUNCHING = "Punching", CONNECTED = "Connected", FAILED = "Failed" }

Connector.PUNCH = 16
Connector.PUNCH_ACK = 17
Connector.CANDIDATE_HOST = "host"
Connector.CANDIDATE_SRFLX = "srflx"
Connector.PUNCH_INTERVAL_MS = 100
Connector.REPORT_MARGIN_MS = 1000
Connector.MIN_PUNCH_BUDGET_MS = 1000
Connector.MAX_CANDIDATES = 16
Connector.CONNECTED_IDLE_MS = 60000
Connector.PUNCH_RECORD_MS = 5000
Connector.TRIGGERED_PUNCHES = 5
Connector.KEEP_MAPPING_MS = 5000
Connector.MAX_PLAYERS = 40

local PUNCH_DATAGRAM_LENGTH = Packet.OVERHEAD + 5
local MAX_EARLY_PEERS = 64
local MAX_RECEIVES_PER_UPDATE = 256

local State = Connector.State

local function isIpv4(ip)
	if type(ip) ~= "string" then
		return false
	end
	local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	return a and tonumber(a) <= 255 and tonumber(b) <= 255 and tonumber(c) <= 255 and tonumber(d) <= 255 or false
end
Connector.isIpv4 = isIpv4

local function addr(ip, port)
	return { ip = ip, port = port, key = ip .. ":" .. port }
end
Connector.addr = addr

local function integer(t, k, default)
	local v = type(t) == "table" and t[k] or nil
	if type(v) == "number" and v == math.floor(v) then
		return v
	end
	return default
end

local function str(t, k)
	local v = type(t) == "table" and t[k] or nil
	return type(v) == "string" and v or nil
end

local function u32(n)
	return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local function readU32(s, i)
	local a, b, c, d = s:byte(i, i + 3)
	return ((a * 256 + b) * 256 + c) * 256 + d
end

local function newPeer(cxId, netId)
	return { cxId = cxId, netId = netId, candidates = {}, triggered = {}, triggeredCount = 0, reached = false, roundTripMs = -1 }
end

local function hasCandidate(peer, a)
	for _, c in ipairs(peer.candidates) do
		if c.key == a.key then
			return true
		end
	end
	return false
end

--- Moves a peer's address only for a datagram later than the one it came from.
function Connector.moveAddress(peer, from, epoch, sequence)
	local count = Packet.epochCount(epoch)
	if peer.addressFromDatagram and (count < peer.addressEpochCount or (count == peer.addressEpochCount and sequence <= peer.addressSequence)) then
		return
	end
	peer.address = from
	peer.addressFromDatagram = true
	peer.addressEpochCount = count
	peer.addressSequence = sequence
end

--- probe: the NatProbe. send(service, operation, data, cb) defaults to the client's.
function Connector.new(client, probe, send)
	local self = setmetatable({}, Connector)
	self.client = client
	self.probe = probe
	self.send = send or function(service, operation, data, cb)
		client:sendRequest(service, operation, data, cb)
	end
	self.state = State.NONE
	self.attempt = 0
	self.peers = {}
	self.peersByNetId = {}
	self.early = {}
	self.earlyCount = 0
	self.punches = {}
	self.nextPunchId = 0
	self.unusablePeers = {}
	-- May trigger iOS's local network permission prompt
	self.includeLocalAddresses = Platform.osName ~= "iOS"
	return self
end

function Connector:nowMs()
	return self.nowForTests and self.nowForTests() or Platform.now() * 1000
end

function Connector:_log(msg)
	self.lastNote = msg
	if self.client and self.client.debug then
		Platform.log("Direct connect: " .. msg)
	end
end

function Connector:msLeft()
	if self.state ~= State.GATHERING and self.state ~= State.PUNCHING then
		return -1
	end
	return math.max(0, math.floor(self.deadlineMs - self:nowMs()))
end

function Connector.isDirectConnectEvent(operation)
	return type(operation) == "string" and operation:upper():sub(1, 14) == "DIRECT_CONNECT"
end

--- Takes an RTT message (decoded) before the game's callbacks; true means the library keeps it.
--- A DIRECT_CONNECT passed on loses its pair keys.
function Connector:filterEvent(msg)
	if type(msg) ~= "table" or msg.service ~= "lobby" or type(msg.operation) ~= "string" then
		return false
	end
	local op = msg.operation:upper()
	local data = type(msg.data) == "table" and msg.data or nil
	if op == "ROOM_READY" then
		if not self.standAside then
			self:onRoomReady(data)
		end
		return false
	end
	local isDirect = Connector.isDirectConnectEvent(op)
	if not self.standAside and (self.handedOverOwner or self.state == State.CONNECTED) and not isDirect then
		self:_noteLobbyOwner(data)
		return false
	end
	if not isDirect then
		return false
	end
	if self:onLobbyEvent(op, data) then
		return true
	end
	if op == "DIRECT_CONNECT" and not self.standAside and data and type(data.peers) == "table" then
		for _, peer in ipairs(data.peers) do
			if type(peer) == "table" then
				peer.pairKey = nil
			end
		end
	end
	return false
end

function Connector:onLobbyEvent(op, data)
	if not data or self.standAside then
		return false
	end
	if op == "DIRECT_CONNECT" then
		self:_onDirectConnect(data)
		return false
	elseif op == "DIRECT_CONNECT_CANDIDATES" then
		self:_onCandidates(data)
		return true
	elseif op == "DIRECT_CONNECT_FAILED" then
		if str(data, "lobbyId") == self.lobbyId and self.state ~= State.NONE then
			self:_log("brainCloud gave the attempt up (" .. tostring(str(data, "reason")) .. "); the lobby will use its server")
			self.reported = true
			self:_fail()
		end
	end
	return false
end

function Connector:onRttDisconnected()
	if self.state == State.GATHERING or self.state == State.PUNCHING or self.state == State.CONNECTED then
		self:_fail()
	end
	self.early, self.earlyCount = {}, 0
end

--- A direct ROOM_READY for the reached attempt allows takeover; one naming a server closes the socket.
function Connector:onRoomReady(data)
	if not data or self.state ~= State.CONNECTED or str(data, "lobbyId") ~= self.lobbyId then
		return
	end
	local cd = type(data.connectData) == "table" and data.connectData or nil
	if cd and cd.type == "direct" then
		self.roomReady = true
		self.keepAliveRateSecs = math.max(0, integer(cd, "keepAliveRateSecs", 0))
		self.connectedAtMs = self:nowMs()
	else
		self:_log("the lobby is using a server after all; closing the attempt's socket")
		self:_fail()
	end
end

--- Hands over a reached attempt for lobbyId once its direct ROOM_READY has arrived; nil otherwise.
function Connector:takeConnection(lobbyId)
	if self.state ~= State.CONNECTED or not self.roomReady or lobbyId ~= self.lobbyId then
		return nil
	end
	local peers = {}
	for _, p in pairs(self.peers) do
		peers[#peers + 1] = p
	end
	local lobbyOwner = { cxId = self.lobbyOwnerCxId or self.ownerCxId }
	local connection = {
		lobbyId = self.lobbyId,
		udp = self.udp,
		session = self.session,
		ownerCxId = self.ownerCxId,
		peers = peers,
		keepAliveRateSecs = self.keepAliveRateSecs or 0,
		lobbyOwner = lobbyOwner,
	}
	self.handedOverLobbyId = self.lobbyId
	self.handedOverOwner = lobbyOwner
	self.udp, self.session = nil, nil
	self.punches = {}
	self.state = State.NONE
	self.attempt = self.attempt + 1
	return connection
end

function Connector:_noteLobbyOwner(data)
	local lobbyId = str(data, "lobbyId")
	local owner = str(data and data.lobby, "ownerCxId")
	if not lobbyId or not owner then
		return
	end
	if self.handedOverOwner and lobbyId == self.handedOverLobbyId then
		self.handedOverOwner.cxId = owner
	end
	if self.state == State.CONNECTED and lobbyId == self.lobbyId then
		self.lobbyOwnerCxId = owner
	end
end

-- DIRECT_CONNECT

function Connector:_onDirectConnect(data)
	self:_close()
	self.attempt = self.attempt + 1
	self.peers, self.peersByNetId, self.peerCount = {}, {}, 0
	self.punches = {}
	self.reported = false
	self.roomReady = false
	self.keepAliveRateSecs = 0
	self.lobbyId = str(data, "lobbyId")
	self.ownerCxId = str(data, "ownerCxId")
	self.lobbyOwnerCxId = nil
	local cipher = str(data, "cipher")
	local timeoutSecs = integer(data, "timeoutSecs", 0)
	local myNetId = integer(data, "netId", -1)

	local pairKeys, everyPeerHasAKey = {}, true
	self.unusablePeers = {}
	local unusableSeen = {}
	for _, entry in ipairs(type(data.peers) == "table" and data.peers or {}) do
		local cxId, netId = str(entry, "cxId"), integer(entry, "netId", -1)
		if not cxId or netId < 0 or netId >= Connector.MAX_PLAYERS or self.peers[cxId] or self.peersByNetId[netId] then
			if cxId and not self.peers[cxId] and not unusableSeen[cxId] then
				unusableSeen[cxId] = true
				self.unusablePeers[#self.unusablePeers + 1] = cxId
			end
		else
			local peer = newPeer(cxId, netId)
			self.peers[cxId] = peer
			self.peersByNetId[netId] = peer
			self.peerCount = self.peerCount + 1
			local okKey, key = pcall(base64.decode, str(entry, "pairKey") or "")
			if okKey and type(key) == "string" and #key == Packet.PAIR_KEY_LENGTH then
				pairKeys[netId] = key
			else
				everyPeerHasAKey = false
			end
		end
	end
	self.state = State.GATHERING

	local refusal
	local NatProbe = require(ROOT .. ".direct.nat_probe")
	refusal = NatProbe.unsupportedReason()
	if not refusal and (not self.probe or not self.probe.enabled) then
		refusal = "direct connect is turned off"
	end
	if not refusal and not self.lobbyId then
		refusal = "DIRECT_CONNECT named no lobby"
	end
	if not refusal and self.peerCount == 0 then
		refusal = "DIRECT_CONNECT named no peers"
	end
	if not refusal and not Packet.isSupported(cipher) then
		refusal = "this library does not support the cipher " .. tostring(cipher or "(none)")
	end
	if not refusal and not everyPeerHasAKey then
		refusal = "a peer came without a usable pairKey"
	end
	if not refusal and (myNetId < 0 or myNetId >= Connector.MAX_PLAYERS) then
		refusal = "this player's net id is not usable: " .. myNetId
	end
	if not refusal and #self.unusablePeers > 0 then
		refusal = "a peer's net id is not usable"
	end
	if not refusal then
		local ok, sessionOrErr = pcall(Packet.Session.new, cipher, myNetId, pairKeys)
		if ok then
			self.session = sessionOrErr
		else
			refusal = "the attempt's details are not usable: " .. tostring(sessionOrErr)
		end
	end
	if refusal then
		self:_log(refusal .. ", so every peer is reported as not reached")
		self:_report()
		self:_fail()
		return
	end

	local budgetMs = self.punchBudgetMsForTests or math.max(Connector.MIN_PUNCH_BUDGET_MS, timeoutSecs * 1000 - Connector.REPORT_MARGIN_MS)
	self.deadlineMs = self:nowMs() + budgetMs
	self:_log("lobby " .. self.lobbyId .. ": net id " .. myNetId .. ", " .. self.peerCount .. " peer(s), cipher " .. cipher .. ", " .. budgetMs .. " ms to connect")

	local udp = Platform.udp4()
	local ok, err = udp:setsockname("0.0.0.0", 0)
	if not ok then
		pcall(udp.close, udp)
		self:_log("could not open a UDP socket (" .. tostring(err) .. "), so every peer is reported as not reached")
		self:_report()
		self:_fail()
		return
	end
	udp:settimeout(0)
	self.udp = udp
	self:_gather()
end

function Connector:port()
	if not self.udp then
		return 0
	end
	local _, port = self.udp:getsockname()
	return tonumber(port) or 0
end

--- STUN for this socket's public address (the network test's was another socket's).
function Connector:_gather()
	self.gathering = { started = self:nowMs() }
	local servers = self.probe and self.probe.stunServers and self.probe:stunServers() or {}
	if #servers > 0 then
		-- One address is enough here: the mapping was classified by the network test
		self.gathering.servers = servers
		self.gathering.probe = Stun.newProbe(self.udp, { servers[1] }, self.probe.stunToken, 2, 300)
	end
end

--- This machine's LAN-usable IPv4 addresses: the route to STUN, and the host name's addresses.
function Connector.localAddresses(stunServers)
	local socket = Platform.socket
	local found, seen = {}, {}
	local function add(ip)
		if isIpv4(ip) and not seen[ip] and not ip:find("^127%.") and not ip:find("^169%.254%.") and not ip:find("^0%.") then
			seen[ip] = true
			found[#found + 1] = ip
		end
	end
	if stunServers and stunServers[1] then
		-- Connecting a UDP socket sends nothing: it only picks the local address the route uses
		local probe = Platform.udp4()
		if probe and probe:setpeername(stunServers[1][1], stunServers[1][2]) then
			add((probe:getsockname()))
		end
		if probe then
			probe:close()
		end
	end
	local okName, name = pcall(socket.dns.gethostname)
	if okName and name then
		local okIp, _, info = pcall(socket.dns.toip, name)
		if okIp and info and info.ip then
			for _, ip in ipairs(info.ip) do
				add(ip)
			end
		end
	end
	return found
end

local function candidate(type_, ip, port)
	return { type = type_, ip = ip, port = port }
end

function Connector:_finishGathering()
	local g = self.gathering
	if g.probe and not g.probe:update(self:nowMs()) then
		return
	end
	local public, detail
	if g.probe then
		local r = g.probe:getResults()[1]
		if r and r.ip then
			public = r
		else
			detail = r and r.error
		end
	end
	local locals = {}
	if self.includeLocalAddresses then
		local ok, list = pcall(self.localAddressesForTests or Connector.localAddresses, g.servers)
		if ok then
			locals = list
		else
			detail = (detail and detail .. "; " or "") .. "local addresses: " .. tostring(list)
		end
	end
	self.gathering = nil

	local port = self:port()
	local mine = {}
	if public then
		mine[#mine + 1] = candidate(Connector.CANDIDATE_SRFLX, public.ip, public.port)
	end
	for _, ip in ipairs(locals) do
		if #mine >= Connector.MAX_CANDIDATES then
			break
		end
		if not (public and ip == public.ip and port == public.port) then
			mine[#mine + 1] = candidate(Connector.CANDIDATE_HOST, ip, port)
		end
	end
	if not public then
		self:_log("STUN gave no public address for the socket" .. (detail and (" (" .. detail .. ")") or "") .. "; offering local addresses only")
	end
	if #mine == 0 then
		self:_log("no address to offer, so every peer is reported as not reached")
		self:_report()
		self:_fail()
		return
	end
	self:_post("SEND_DIRECT_CONNECT_CANDIDATES", { lobbyId = self.lobbyId, candidates = json.array(mine) }, "sending this player's addresses failed: ")
	self:_log("sent " .. #mine .. " address(es); punching")

	for from, e in pairs(self.early) do
		local peer = self.peers[from]
		if e.lobbyId == self.lobbyId and peer then
			self:_addCandidates(peer, e.addresses)
		end
	end
	self.early, self.earlyCount = {}, 0
	self.state = State.PUNCHING
	self.lastPunchMs = self:nowMs() - Connector.PUNCH_INTERVAL_MS
end

-- DIRECT_CONNECT_CANDIDATES

function Connector:_onCandidates(data)
	local from = str(data, "cxId")
	if not from then
		return
	end
	local addresses = {}
	for _, e in ipairs(type(data.candidates) == "table" and data.candidates or {}) do
		local ip, port = str(e, "ip"), integer(e, "port", 0)
		-- IPv4 only, for now; the socket is IPv4
		if isIpv4(ip) and port > 0 and port <= 65535 then
			addresses[#addresses + 1] = addr(ip, port)
		end
		if #addresses >= Connector.MAX_CANDIDATES then
			break
		end
	end
	local lobbyId = str(data, "lobbyId")
	local thisAttempt = lobbyId ~= nil and lobbyId == self.lobbyId
	if thisAttempt and self.state == State.PUNCHING then
		local peer = self.peers[from]
		if peer then
			self:_addCandidates(peer, addresses)
		end
	elseif thisAttempt and self.state == State.CONNECTED then
		-- Every peer is reached already
	elseif lobbyId and (self.earlyCount < MAX_EARLY_PEERS or self.early[from]) then
		-- Can overtake DIRECT_CONNECT or arrive while gathering: kept until ours are sent
		if not self.early[from] then
			self.earlyCount = self.earlyCount + 1
		end
		self.early[from] = { lobbyId = lobbyId, addresses = addresses }
	end
end

function Connector:_addCandidates(peer, addresses)
	for _, a in ipairs(addresses) do
		if #peer.candidates >= Connector.MAX_CANDIDATES then
			break
		end
		if not hasCandidate(peer, a) then
			peer.candidates[#peer.candidates + 1] = a
		end
	end
end

-- UPDATE

function Connector:update()
	if self.standAside then
		return
	end
	local s = self.state
	if s == State.GATHERING then
		if self.udp and self.gathering then
			self:_receive()
			if self.state == State.GATHERING then
				self:_finishGathering()
			end
		end
		if self.state == State.GATHERING and self:_pastDeadline() then
			self:_log("still gathering addresses at the deadline")
			self:_report()
			self:_fail()
		end
	elseif s == State.PUNCHING then
		if self.probe and not self.probe.enabled then
			self:_log("direct connect was turned off during the attempt")
			self:_report()
			self:_fail()
			return
		end
		self:_receive()
		if self.state ~= State.PUNCHING then
			return
		end
		local all = self:_allReached()
		if all or self:_pastDeadline() then
			self:_report()
			if all then
				self.state = State.CONNECTED
				self.connectedAtMs = self:nowMs()
				self.lastKeepMappingMs = self.connectedAtMs
			else
				self:_fail()
			end
			return
		end
		self:_punch()
	elseif s == State.CONNECTED then
		-- Peers may still be punching: keep answering until the connection takes over
		self:_receive()
		if self.state == State.CONNECTED and self:nowMs() - self.connectedAtMs > Connector.CONNECTED_IDLE_MS then
			self:_log("nothing took the connection over; closing it")
			self:_fail()
			return
		end
		self:_keepMappings()
	end
end

function Connector:_keepMappings()
	local now = self:nowMs()
	if now - self.lastKeepMappingMs < (self.keepMappingMsForTests or Connector.KEEP_MAPPING_MS) then
		return
	end
	self.lastKeepMappingMs = now
	self:_prunePunches(now)
	for _, peer in pairs(self.peers) do
		if peer.address then
			self:_punchAt(peer, peer.address, now)
		end
	end
end

function Connector:_pastDeadline()
	return self:nowMs() >= self.deadlineMs
end

function Connector:_allReached()
	for _, peer in pairs(self.peers) do
		if not peer.reached then
			return false
		end
	end
	return true
end

function Connector:_punch()
	local now = self:nowMs()
	if now - self.lastPunchMs < Connector.PUNCH_INTERVAL_MS then
		return
	end
	self.lastPunchMs = now
	self:_prunePunches(now)
	for _, peer in pairs(self.peers) do
		if not peer.reached then
			for _, a in ipairs(peer.candidates) do
				self:_punchAt(peer, a, now)
			end
			-- Addresses still owed punches; paid-up ones, and ones now candidates, are dropped
			for key, t in pairs(peer.triggered) do
				local isCandidate, owed = hasCandidate(peer, t.addr), t.owed
				if owed <= 1 or isCandidate then
					peer.triggered[key] = nil
					peer.triggeredCount = peer.triggeredCount - 1
				else
					t.owed = owed - 1
				end
				if owed >= 1 and not isCandidate then
					self:_punchAt(peer, t.addr, now)
				end
			end
		end
	end
end

function Connector:_punchAt(peer, a, now)
	self.nextPunchId = (self.nextPunchId + 1) % 4294967296
	local id = self.nextPunchId
	self.punches[id] = { peer = peer, sentAtMs = now }
	self:_sendTo(peer, Connector.PUNCH, id, a)
end

function Connector:_prunePunches(now)
	local limit = self.punchRecordMsForTests or Connector.PUNCH_RECORD_MS
	for id, p in pairs(self.punches) do
		if now - p.sentAtMs > limit then
			self.punches[id] = nil
		end
	end
end

function Connector:_sendTo(peer, type_, id, a)
	local ok, datagram = pcall(function()
		return self.session:senderFor(peer.netId):seal(string.char(type_) .. u32(id))
	end)
	if ok then
		-- An address this network can't route to fails here, harmlessly
		self.udp:sendto(datagram, a.ip, a.port)
	end
end

function Connector:_receive()
	for _ = 1, MAX_RECEIVES_PER_UPDATE do
		if not self.udp then
			return
		end
		local data, ip, port = self.udp:receivefrom()
		if not data then
			return
		end
		if self.gathering then
			-- Nothing but STUN is read while gathering
			if self.gathering.probe then
				self.gathering.probe:onDatagram(data)
			end
		else
			self:_handle(data, addr(ip, port))
		end
	end
end

function Connector:_handle(datagram, from)
	-- Only punches are exchanged here: anything else is dropped before any key is used
	if #datagram ~= PUNCH_DATAGRAM_LENGTH then
		return
	end
	local sender, _, epoch, sequence = Packet.readHeader(datagram)
	local peer = sender and self.peersByNetId[sender]
	if not peer then
		return
	end
	self.datagramsOpened = (self.datagramsOpened or 0) + 1
	local packet = self.session:receiverFor(sender):open(datagram)
	if not packet or #packet ~= 5 then
		return
	end
	local t = packet:byte(1)
	if t ~= Connector.PUNCH and t ~= Connector.PUNCH_ACK then
		return
	end
	-- Authenticated, so from the peer: send there from now on, unless a newer datagram moved it
	Connector.moveAddress(peer, from, epoch, sequence)
	local id = readU32(packet, 2)
	if t == Connector.PUNCH then
		self:_sendTo(peer, Connector.PUNCH_ACK, id, from)
		-- A punch from a non-candidate address earns it a few punches (like ICE triggered checks)
		if not peer.reached and not hasCandidate(peer, from) then
			local existing = peer.triggered[from.key]
			if existing then
				existing.owed = Connector.TRIGGERED_PUNCHES - 1
			elseif peer.triggeredCount < Connector.MAX_CANDIDATES then
				peer.triggered[from.key] = { addr = from, owed = Connector.TRIGGERED_PUNCHES - 1 }
				peer.triggeredCount = peer.triggeredCount + 1
				self:_punchAt(peer, from, self:nowMs())
			end
		end
	elseif not peer.reached then
		local sent = self.punches[id]
		if not sent or sent.peer ~= peer then
			return
		end
		peer.reached = true
		peer.roundTripMs = math.floor(self:nowMs() - sent.sentAtMs + 0.5)
		self:_log("reached net id " .. peer.netId .. ", round trip " .. peer.roundTripMs .. " ms")
	end
end

-- REPORTING

function Connector:_report()
	if self.reported or not self.lobbyId or ((self.peerCount or 0) == 0 and #self.unusablePeers == 0) then
		return
	end
	self.reported = true
	local peers = {}
	for _, peer in pairs(self.peers) do
		peers[peer.cxId] = peer.reached
	end
	for _, cxId in ipairs(self.unusablePeers) do
		peers[cxId] = false
	end
	self:_post("DIRECT_CONNECT_RESULT", { lobbyId = self.lobbyId, peers = json.object(peers) }, "reporting the result failed: ")
end

function Connector:_post(operation, data, failureLog)
	self.send("lobby", operation, data, function(ok, result)
		if not ok then
			self:_log(failureLog .. tostring(result and result.status) .. " " .. tostring(result and result.reason_code) ..
				" " .. tostring(result and result.status_message))
		end
	end)
end

function Connector:_fail()
	self:_close()
	self.punches = {}
	self.state = State.FAILED
end

function Connector:_close()
	if self.session then
		self.session:clear()
		self.session = nil
	end
	if self.udp then
		pcall(self.udp.close, self.udp)
		self.udp = nil
	end
	self.gathering = nil
end

-- LOGGING

--- An RTT message safe to log: pair keys and other players' addresses redacted.
function Connector.redactForLog(text)
	if type(text) ~= "string" then
		return text
	end
	text = text:gsub('"pairKey"%s*:%s*"[^"]*"', '"pairKey":"(redacted)"')
	text = text:gsub('"candidates"%s*:%s*%b[]', '"candidates":"(redacted)"')
	return text
end

return Connector
