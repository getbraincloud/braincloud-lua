-- Stands in for the relay server in a direct-connected lobby, as the C# DirectMeshTransport: one UDP
-- socket for all peers, one reliable channel per peer, and the relay's system messages raised locally.
-- Datagrams are sealed with the attempt's Session; only one that opens can move a peer's address.
-- listener: onSystem(msg), onRelay(netId, packet). Pumped from update().

local ROOT = (...):match("^(.*)%.[^%.]+%.[^%.]+$")
local Platform = require(ROOT .. ".platform.core")
local Packet = require(ROOT .. ".direct.packet")
local Connector = require(ROOT .. ".direct.connector")
local Channel = require(ROOT .. ".direct.reliable")
local json = require(ROOT .. ".lib.json")

local Mesh = {}
Mesh.__index = Mesh

Mesh.RELAY = 2
Mesh.ACK = 3
Mesh.PING = 20
Mesh.PONG = 21
Mesh.DISCONNECT = 22
Mesh.END_MATCH = 23
Mesh.OWNER = 24
Mesh.CONTROL_ACK = 25

Mesh.PEER_TIMEOUT_MS = 10000
Mesh.CONNECT_TIMEOUT_MS = Connector.CONNECTED_IDLE_MS
Mesh.RESUME_WINDOW_MS = 60000
Mesh.CONTROL_RESEND_MS = 200
Mesh.CONTROL_GIVE_UP_MS = 5000
Mesh.LEAVE_LINGER_MS = 1000
Mesh.END_MATCH_LINGER_MS = 1000
Mesh.DISCONNECT_COPIES = 3
Mesh.END_MATCH_TOO_BIG = "the END_MATCH payload is too big: "
Mesh.MAX_PACKET_LENGTH = Packet.MAX_DATAGRAM_LENGTH - Packet.OVERHEAD
-- Silence before a peer shows as quiet; lost at PEER_TIMEOUT_MS
Mesh.QUIET_AFTER_MS = 2000

-- Too short to be a packet, so peers drop it unread
local KEEP_MAPPING = "\0"
local RELAY_HEADER_LENGTH = 9
local MAX_RECEIVES_PER_UPDATE = 256
local MAX_CONTROLS_SEEN = 32
local RELIABLE_BIT = 0x8000
local ORDERED_BIT = 0x4000
local MAX_PLAYERS = 40
local U32 = 4294967296

local function u32(n)
	n = n % U32
	return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local function readU32(s, i)
	local a, b, c, d = s:byte(i, i + 3)
	return ((a * 256 + b) * 256 + c) * 256 + d
end

local function u16(n)
	return string.char(math.floor(n / 256) % 256, n % 256)
end

--- The relay header's 6 mask bytes: player n at bit 47 - n, the low byte left for the sender.
function Mesh.encodePlayerMask(playerMask)
	local bytes = { 0, 0, 0, 0, 0, 0 }
	for n = 0, MAX_PLAYERS - 1 do
		if math.floor(playerMask / 2 ^ n) % 2 == 1 then
			local b = 47 - n
			local idx = 6 - math.floor(b / 8)
			bytes[idx] = bytes[idx] + 2 ^ (b % 8)
		end
	end
	return string.char(bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6])
end

--- Whether net id n is in the 6 mask bytes.
function Mesh.maskHas(maskBytes, n)
	local b = 47 - n
	local v = maskBytes:byte(6 - math.floor(b / 8))
	return math.floor(v / 2 ^ (b % 8)) % 2 == 1
end

local function profileIdOf(cxId)
	if type(cxId) ~= "string" then
		return nil
	end
	local a, b, c = cxId:match("^([^:]*):([^:]*):([^:]*)$")
	return a and b or nil
end
Mesh.profileIdOf = profileIdOf

local function addProfileId(msg, key, cxId)
	local p = profileIdOf(cxId)
	if p then
		msg[key] = p
	end
end

--- connection: from Connector:takeConnection (or a resume ticket). send(service, op, data, cb) for lobby calls.
function Mesh.new(connection, myCxId, listener, client, send)
	local self = setmetatable({}, Mesh)
	self.client = client
	self.lobbyOwner = connection.lobbyOwner or { cxId = connection.ownerCxId }
	self.send = send or (client and function(service, op, data, cb)
		client:sendRequest(service, op, data, cb)
	end)
	self.listener = listener
	self.udp = connection.udp
	self.session = connection.session
	self.lobbyId = connection.lobbyId
	self.ownerCxId = connection.ownerCxId
	self.keepAliveMs = math.max(0, connection.keepAliveRateSecs or 0) * 1000
	self.myCxId = myCxId
	self.myNetId = self.session.netId
	self.version = client and client.getBrainCloudClientVersion and client:getBrainCloudClientVersion() or nil
	self.peers, self.peersByNetId, self.controls = {}, {}, {}
	self.nextControlId = 0
	self.lingerUntilMs = 0
	self.ownershipConfirmed = true
	self.pingIntervalMs = 1000
	local sources = {}
	for _, p in ipairs(connection.peers) do
		sources[#sources + 1] = p
	end
	table.sort(sources, function(a, b)
		return a.netId < b.netId
	end)
	for _, src in ipairs(sources) do
		local peer = {
			cxId = src.cxId,
			netId = src.netId,
			-- Keep the address's provenance across the handover, so only a later datagram moves it
			address = src.address,
			addressFromDatagram = src.addressFromDatagram,
			addressEpochCount = src.addressEpochCount or 0,
			addressSequence = src.addressSequence or 0,
			connected = false,
			lost = false,
			roundTripMs = -1,
			lastHeardMs = 0,
			channel = Channel.new(),
			controlsSeen = {},
			resumed = connection.resumed == true,
		}
		peer.resend = function(packet)
			return self:_sendTo(peer, packet)
		end
		self.peers[#self.peers + 1] = peer
		self.peersByNetId[peer.netId] = peer
		if connection.resumed then
			-- New epoch, so peers take this player back
			self.session:restartSender(peer.netId)
		end
	end
	if connection.resumed then
		self.ownerElected = true
	end
	self.resumed = connection.resumed == true
	return self
end

function Mesh:_log(msg)
	self.lastNote = msg
	if self.client and self.client.debug then
		Platform.log("Direct mesh: " .. msg)
	end
end

function Mesh:_isOwner()
	return self.ownerCxId == self.myCxId
end

function Mesh:_isLobbyOwner()
	return self.lobbyOwner.cxId == self.myCxId
end

--- The longest round trip to a connected peer, ms, or -1.
function Mesh:roundTripMs()
	local longest = -1
	for _, p in ipairs(self.peers) do
		if p.connected and not p.lost and p.roundTripMs > longest then
			longest = p.roundTripMs
		end
	end
	return longest
end

--- Per-peer state for DIRECT_STATUS.
function Mesh:peerStatuses(nowMs)
	local out = {}
	for _, p in ipairs(self.peers) do
		local state
		if p.lost then
			state = p.leftGracefully and "left" or "lost"
		elseif not p.connected then
			state = "waiting"
		elseif nowMs - p.lastHeardMs > Mesh.QUIET_AFTER_MS then
			state = "quiet"
		else
			state = "connected"
		end
		out[#out + 1] = {
			cxId = p.cxId,
			netId = p.netId,
			state = state,
			rttMs = p.roundTripMs,
			silentMs = (p.connected and not p.lost) and math.floor(nowMs - p.lastHeardMs) or -1,
		}
	end
	return out
end

--- Raises this player's CONNECT and pings every peer.
function Mesh:start(nowMs)
	if self.started then
		return
	end
	self.started = true
	self.startMs = nowMs
	if self.resumed then
		self:_discardBuffered()
	end
	self.lastPingMs = nowMs
	self:_log("lobby " .. tostring(self.lobbyId) .. ": net id " .. self.myNetId .. ", " .. #self.peers .. " peer(s)")
	local connect = { op = "CONNECT", cxId = self.myCxId, ownerCxId = self.ownerCxId, netId = self.myNetId, version = self.version }
	addProfileId(connect, "profileId", self.myCxId)
	addProfileId(connect, "ownerId", self.ownerCxId)
	self.listener.onSystem(connect)
	self:_ping(nowMs)
	if self.keepAliveMs > 0 and (self:_isOwner() or self:_isLobbyOwner()) then
		self:_keepAlive(nowMs)
	end
end

-- SENDING

local function relayPacket(myNetId, flagsAndId, maskBytes, data)
	return string.char(Mesh.RELAY) .. u16(flagsAndId) .. maskBytes:sub(1, 5) .. string.char(myNetId) .. data
end

--- One copy, with its own packet id, to each connected peer in playerMask; echoes to this player if its bit is set.
function Mesh:sendRelay(data, playerMask, reliable, ordered, channel, nowMs)
	if self.closing then
		return
	end
	channel = channel or 0
	local flags = (reliable and RELIABLE_BIT or 0) + (ordered and ORDERED_BIT or 0) + (channel % 4) * 4096
	local mask = Mesh.encodePlayerMask(playerMask)
	local stream = u16(flags) .. mask
	for _, peer in ipairs(self.peers) do
		if math.floor(playerMask / 2 ^ peer.netId) % 2 == 1 and peer.connected and not peer.lost then
			local packetId = peer.channel:nextPacketId(stream)
			local packet = relayPacket(self.myNetId, flags + packetId, mask, data)
			self:_sendTo(peer, packet)
			if reliable then
				-- Keyed by the header as sent, which the peer's ACK echoes
				peer.channel:trackReliable(packet:sub(2, 9), packet, channel, nowMs)
			end
		end
	end
	if math.floor(playerMask / 2 ^ self.myNetId) % 2 == 1 then
		self.listener.onRelay(self.myNetId, relayPacket(self.myNetId, flags, mask, data))
	end
end

--- Owner only: END_MATCH to every peer until acknowledged, ROOM_STOPPED, and END_MATCH locally.
--- Returns an error message, or nil.
function Mesh:endMatch(payload, nowMs)
	if self.closing or self.leaving then
		return "the connection is closing"
	end
	if self.endMatchSent or self.matchEnded then
		return nil
	end
	if not self:_isOwner() then
		return "only the owner may end the match"
	end
	payload = payload or {}
	local body = json.encode(payload)
	if 3 + #body > Mesh.MAX_PACKET_LENGTH then
		return Mesh.END_MATCH_TOO_BIG .. #body .. " bytes, at most " .. (Mesh.MAX_PACKET_LENGTH - 3)
	end
	-- Unconnected peers too, as the relay ends it for everyone
	self:_sendControl(Mesh.END_MATCH, body, nowMs, true)
	self.endMatchSent = true
	-- Not if this player may be the one cut off
	if self.ownershipConfirmed and (not self:_everyPeerLost() or self.lastLossGraceful) then
		self:_roomStopped()
	end
	self:_raiseEndMatch(payload, nowMs, false)
	return nil
end

function Mesh:_roomStopped()
	if self.keepAliveMs <= 0 or self.stoppedSent then
		return
	end
	self.stoppedSent = true
	self:_postLobby("ROOM_STOPPED", "telling brainCloud the match stopped failed: ")
end

--- Tells every peer this player is leaving (several copies); close follows.
function Mesh:sendDisconnect()
	if self.closing or self.endMatchSent or self.matchEnded then
		return
	end
	self.leaving = true
	for _, peer in ipairs(self.peers) do
		if not peer.lost then
			self:_sendDisconnect(peer)
		end
	end
	if self.started and self:_everyPeerLost() then
		self:_stopIfLastToLeave()
	end
end

function Mesh:_sendDisconnect(peer)
	for _ = 1, Mesh.DISCONNECT_COPIES do
		self:_sendTo(peer, string.char(Mesh.DISCONNECT))
	end
end

function Mesh:_ping(nowMs)
	local packet = string.char(Mesh.PING) .. u32(math.floor(nowMs))
	for _, peer in ipairs(self.peers) do
		-- Unconnected peers too: tells them this player has connected, and keeps the path open
		if not peer.lost then
			self:_sendTo(peer, packet)
		end
	end
end

function Mesh:_sendControl(type_, body, nowMs, toUnconnected)
	self.nextControlId = (self.nextControlId + 1) % 65536
	local control = { packet = string.char(type_) .. u16(self.nextControlId) .. body, awaiting = {}, firstMs = nowMs, lastMs = nowMs }
	for _, peer in ipairs(self.peers) do
		if not peer.lost and (peer.connected or toUnconnected) then
			control.awaiting[#control.awaiting + 1] = peer
			self:_sendTo(peer, control.packet)
		end
	end
	if #control.awaiting > 0 then
		self.controls[#self.controls + 1] = control
	end
end

function Mesh:_processControls(nowMs)
	for i = #self.controls, 1, -1 do
		local c = self.controls[i]
		for j = #c.awaiting, 1, -1 do
			if c.awaiting[j].lost then
				table.remove(c.awaiting, j)
			end
		end
		if #c.awaiting == 0 or nowMs - c.firstMs > Mesh.CONTROL_GIVE_UP_MS then
			if #c.awaiting > 0 then
				self:_log("gave up waiting for " .. #c.awaiting .. " peer(s) to acknowledge packet type " .. c.packet:byte(1))
			end
			table.remove(self.controls, i)
		elseif nowMs - c.lastMs >= Mesh.CONTROL_RESEND_MS then
			c.lastMs = nowMs
			for _, peer in ipairs(c.awaiting) do
				self:_sendTo(peer, c.packet)
			end
		end
	end
end

function Mesh:_sendTo(peer, packet)
	if self.closed or not peer.address or #packet > Mesh.MAX_PACKET_LENGTH then
		return false
	end
	local ok, datagram = pcall(function()
		return self.session:senderFor(peer.netId):seal(packet)
	end)
	if not ok then
		return false
	end
	if self.dropForTests and self.dropForTests(peer.netId, packet) then
		return true
	end
	local sent, err = self.udp:sendto(datagram, peer.address.ip, peer.address.port)
	if not sent then
		-- Lost by UDP anyway; a peer that stays unreachable times out
		self:_log("send to net id " .. peer.netId .. " failed: " .. tostring(err))
		return false
	end
	return true
end

function Mesh:_keepAlive(nowMs)
	self.lastKeepAliveMs = nowMs
	self:_postLobby("ROOM_KEEP_ALIVE", "keeping the lobby alive failed: ", function(reasonCode)
		-- The match stopped, the lobby is gone, or this player left: further keep-alives would be refused, and billed
		if reasonCode == 40001 or reasonCode == 40613 or reasonCode == 40607 then
			self.keepAliveRefused = true
		end
	end)
end

function Mesh:_postLobby(operation, failureLog, onFailure)
	if not self.send or not self.lobbyId then
		return
	end
	self.send("lobby", operation, { lobbyId = self.lobbyId }, function(ok, result)
		if not ok then
			self:_log(failureLog .. tostring(result and result.status) .. " " .. tostring(result and result.reason_code))
			if onFailure then
				onFailure(result and result.reason_code)
			end
		end
	end)
end

-- UPDATE

function Mesh:update(nowMs)
	if not self.started or self.closing then
		return
	end
	self:_receive(nowMs)
	if self.closing then
		return
	end
	for _, peer in ipairs(self.peers) do
		if not peer.lost then
			if peer.connected and nowMs - peer.lastHeardMs > Mesh.PEER_TIMEOUT_MS then
				self:_lose(peer, "nothing heard for " .. (Mesh.PEER_TIMEOUT_MS / 1000) .. " seconds", false, nowMs)
			elseif not peer.connected and nowMs - self.startMs > Mesh.CONNECT_TIMEOUT_MS then
				self:_lose(peer, "it never connected", false, nowMs)
			elseif peer.connected and not peer.channel:processResends(nowMs, peer.resend) then
				self:_lose(peer, "a reliable packet went unacknowledged for " .. (Channel.RELIABLE_GIVE_UP_MS / 1000) .. " seconds", false, nowMs)
			end
		end
	end
	if nowMs - self.lastPingMs >= self.pingIntervalMs then
		self.lastPingMs = nowMs
		self:_ping(nowMs)
	end
	self:_processControls(nowMs)
	self:_keepLostMappings(nowMs)
	-- brainCloud takes keep-alives from any member; none after leaving or stopping (refused, and billed)
	if self.keepAliveMs > 0 and (self:_isOwner() or self:_isLobbyOwner()) and not self.matchEnded and not self.keepAliveRefused
		and not self.leaving and not self.stoppedSent and nowMs - (self.lastKeepAliveMs or 0) >= self.keepAliveMs then
		self:_keepAlive(nowMs)
	end
end

-- Routers can drop an idle UDP mapping in ~30s: keep the path to lost peers open while they can resume
function Mesh:_keepLostMappings(nowMs)
	if self.matchEnded or nowMs - (self.lastKeepMappingMs or 0) < (self.keepMappingMsForTests or Connector.KEEP_MAPPING_MS) then
		return
	end
	self.lastKeepMappingMs = nowMs
	for _, peer in ipairs(self.peers) do
		if peer.lost and peer.connected and nowMs - peer.lostAtMs < Mesh.RESUME_WINDOW_MS then
			Mesh.sendKeepMapping(self.udp, peer.address)
		end
	end
end

function Mesh.sendKeepMapping(udp, address)
	if udp and address then
		pcall(udp.sendto, udp, KEEP_MAPPING, address.ip, address.port)
	end
end

function Mesh:_everyPeerLost()
	for _, peer in ipairs(self.peers) do
		if not peer.lost then
			return false
		end
	end
	return true
end

--- Retries peers lost to silence (not ones that left) in a new epoch. False if none, or the match ended.
function Mesh:resume(nowMs)
	if not self.started or self.closing or self.endMatchSent or self.matchEnded then
		return false
	end
	local any = false
	for _, peer in ipairs(self.peers) do
		-- A quiet peer may already have dropped this player: drop it too, then retry
		if not peer.lost and peer.connected and nowMs - peer.lastHeardMs > Mesh.QUIET_AFTER_MS then
			self:_lose(peer, "resuming after " .. math.floor(nowMs - peer.lastHeardMs) .. " ms of silence", false, nowMs)
		end
		if peer.lost and not peer.leftGracefully and peer.address then
			self.session:restartSender(peer.netId)
			self:_resumePeer(peer)
			any = true
		end
	end
	if not any then
		return false
	end
	self.startMs = nowMs
	self.ownerElected = true
	self:_ping(nowMs)
	return true
end

--- True if updateClosing must still run to finish delivering END_MATCH; otherwise the socket is closed.
function Mesh:close(nowMs, keepForResume)
	self.keepForResume = keepForResume == true
	if self.closed then
		return false
	end
	-- The last player leaving reports the room stopped, but only if the last peer said it was leaving
	if not self.closing and self.started then
		if self:_everyPeerLost() then
			self:_stopIfLastToLeave()
		elseif self.leaving and self.keepAliveMs > 0 and not self.stoppedSent then
			-- Others may be leaving now: listen briefly so the last reports
			self.lingerForLeavers = true
			if nowMs + Mesh.LEAVE_LINGER_MS > self.lingerUntilMs then
				self.lingerUntilMs = nowMs + Mesh.LEAVE_LINGER_MS
			end
		end
	end
	self.closing = true
	if #self.controls == 0 and nowMs >= self.lingerUntilMs then
		self:_closeSocket()
		return false
	end
	return true
end

function Mesh:updateClosing(nowMs)
	if self.closed then
		return false
	end
	self:_receive(nowMs)
	self:_processControls(nowMs)
	if #self.controls == 0 and nowMs >= self.lingerUntilMs then
		self:_closeSocket()
		return false
	end
	return true
end

function Mesh:closeNow()
	self.closing = true
	self.keepForResume = false
	self:_closeSocket()
end

function Mesh:_closeSocket()
	if self.closed then
		return
	end
	self.closed = true
	self.controls = {}
	-- Not once ROOM_STOPPED is sent: the server has ended the match
	if self.keepForResume and self.started and not self.matchEnded and not self.endMatchSent and not self.stoppedSent then
		local peers = {}
		for _, p in ipairs(self.peers) do
			peers[#peers + 1] = {
				cxId = p.cxId,
				netId = p.netId,
				address = p.address,
				addressFromDatagram = p.addressFromDatagram,
				addressEpochCount = p.addressEpochCount,
				addressSequence = p.addressSequence,
			}
		end
		-- An owner that leaves hands over to whoever the others elect, so returns as a player
		local owner = self:_isOwner() and (self:_successorCxId() or self.ownerCxId) or self.ownerCxId
		self.resumeTicket = {
			lobbyId = self.lobbyId,
			udp = self.udp,
			session = self.session,
			ownerCxId = owner,
			peers = peers,
			keepAliveRateSecs = self.keepAliveMs / 1000,
			lobbyOwner = self.lobbyOwner,
			resumed = true,
		}
		self:_log("kept for resuming the match")
		return
	end
	self.session:clear()
	pcall(self.udp.close, self.udp)
end

-- RECEIVING

function Mesh:_discardBuffered()
	local n = 0
	while true do
		local data = self.udp:receivefrom()
		if not data then
			break
		end
		n = n + 1
	end
	if n > 0 then
		self:_log("discarded " .. n .. " datagram(s) buffered while away")
	end
end

function Mesh:_receive(nowMs)
	for _ = 1, MAX_RECEIVES_PER_UPDATE do
		if self.closed then
			return
		end
		local data, ip, port = self.udp:receivefrom(Packet.MAX_DATAGRAM_LENGTH + 1)
		if not data then
			return
		end
		self:_handle(data, Connector.addr(ip, port), nowMs)
	end
end

local WELL_FORMED = {
	[Connector.PUNCH] = function(n) return n == 5 end,
	[Connector.PUNCH_ACK] = function(n) return n == 5 end,
	[Mesh.PING] = function(n) return n == 5 end,
	[Mesh.PONG] = function(n) return n == 5 end,
	[Mesh.RELAY] = function(n) return n >= RELAY_HEADER_LENGTH end,
	[Mesh.ACK] = function(n) return n == RELAY_HEADER_LENGTH end,
	[Mesh.DISCONNECT] = function(n) return n == 1 end,
	[Mesh.END_MATCH] = function(n) return n >= 3 end,
	[Mesh.OWNER] = function(n) return n == 4 end,
	[Mesh.CONTROL_ACK] = function(n) return n == 3 end,
}

function Mesh:_handle(datagram, from, nowMs)
	local n = #datagram
	if n > Packet.MAX_DATAGRAM_LENGTH or n <= Packet.OVERHEAD then
		return
	end
	local sender, receiver, epoch = Packet.readHeader(datagram)
	if not sender or receiver ~= self.myNetId then
		return
	end
	local peer = self.peersByNetId[sender]
	if not peer then
		return
	end
	local epochCount = Packet.epochCount(epoch)
	-- Lost peers come back only from a later epoch, not a delayed datagram
	if peer.lost and (self.closing or self.matchEnded or epochCount <= (peer.epochAtLoss or 0)) then
		return
	end
	local packet = self.session:receiverFor(sender):open(datagram)
	if not packet or #packet == 0 then
		return
	end
	local t = packet:byte(1)
	local wf = WELL_FORMED[t]
	if not wf or not wf(#packet) then
		return
	end
	local _, _, _, sequence = Packet.readHeader(datagram)

	-- A later epoch from a connected peer: it resumed before it was lost here
	local restarted = not peer.lost and peer.connected and not self.closing and not self.matchEnded
		and peer.addressFromDatagram and epochCount > peer.addressEpochCount
	if peer.lost or restarted then
		if t == Mesh.DISCONNECT then
			return
		end
		self:_resumePeer(peer)
	end

	Connector.moveAddress(peer, from, epoch, sequence)
	peer.lastHeardMs = nowMs

	if self.closing or self.matchEnded then
		-- Only finishing END_MATCH
		if t == Mesh.CONTROL_ACK then
			self:_onControlAck(peer, packet)
		elseif t == Mesh.END_MATCH then
			self:_acknowledge(peer, packet)
		elseif t == Mesh.DISCONNECT and self.lingerForLeavers and not self.stoppedSent then
			self:_onLeftTogether(peer, nowMs)
		end
		return
	end

	if t == Connector.PUNCH then
		-- The peer's punches may still be arriving: answer as the attempt did
		self:_sendTo(peer, string.char(Connector.PUNCH_ACK) .. packet:sub(2))
		return
	elseif t == Connector.PUNCH_ACK then
		return
	elseif t == Mesh.DISCONNECT then
		self:_lose(peer, peer.connected and "it left" or "it left before connecting", true, nowMs)
		return
	end

	-- Anything else means it has taken the connection over too
	if not peer.connected then
		self:_connectPeer(peer, nowMs)
	end

	if t == Mesh.RELAY then
		self:_onRelay(peer, packet, nowMs)
	elseif t == Mesh.ACK then
		peer.channel:acknowledge(packet:sub(2, 9))
	elseif t == Mesh.PING then
		self:_sendTo(peer, string.char(Mesh.PONG) .. packet:sub(2))
	elseif t == Mesh.PONG then
		local rt = (math.floor(nowMs) - readU32(packet, 2)) % U32
		if rt <= Mesh.PEER_TIMEOUT_MS then
			peer.roundTripMs = rt
		end
	elseif t == Mesh.END_MATCH then
		self:_onEndMatch(peer, packet)
	elseif t == Mesh.OWNER then
		self:_onOwner(peer, packet)
	elseif t == Mesh.CONTROL_ACK then
		self:_onControlAck(peer, packet)
	end
end

function Mesh:_resumePeer(peer)
	self:_log("net id " .. peer.netId .. " resumed")
	peer.lost = false
	peer.connected = false
	peer.leftGracefully = false
	peer.leftWithThisPlayer = false
	peer.roundTripMs = -1
	peer.controlsSeen = {}
	peer.channel:reset()
	peer.resumed = true
end

function Mesh:_connectPeer(peer, nowMs)
	peer.connected = true
	peer.lastHeardMs = nowMs
	self:_log("net id " .. peer.netId .. " connected")
	local connect = { op = "CONNECT", cxId = peer.cxId, ownerCxId = self.ownerCxId, netId = peer.netId }
	addProfileId(connect, "profileId", peer.cxId)
	addProfileId(connect, "ownerId", self.ownerCxId)
	self.listener.onSystem(connect)
	-- The elected owner is the lowest connected net id; a returning player doesn't take ownership back
	if peer.resumed then
		if self:_isOwner() then
			self:_sendControl(Mesh.OWNER, string.char(self.myNetId), nowMs)
		end
	elseif self.ownerElected and self:_electedCxId() ~= self.ownerCxId then
		self:_electOwner(nowMs)
	end
end

function Mesh:_onRelay(peer, packet, nowMs)
	-- The mask's low byte names the sender, and must be the peer whose key opened it
	if packet:byte(9) ~= peer.netId then
		return
	end
	-- Only what's addressed to this player, as the relay delivers
	if not Mesh.maskHas(packet:sub(4, 9), self.myNetId) then
		return
	end
	local hi = packet:byte(2)
	if hi >= 128 then
		-- Always, even for a repeat: an earlier ACK may have been lost
		self:_sendTo(peer, string.char(Mesh.ACK) .. packet:sub(2, 9))
	end
	local ok = peer.channel:receive(packet, function(netId, p)
		self.listener.onRelay(netId, p)
	end)
	if not ok then
		self:_sendDisconnect(peer)
		self:_lose(peer, "too many packets arrived out of order", false, nowMs)
	end
end

function Mesh:_onEndMatch(peer, packet)
	if not self:_acknowledge(peer, packet) then
		return
	end
	local ok, payload = pcall(json.decode, packet:sub(4))
	if not ok or type(payload) ~= "table" then
		-- As the relay: a bad payload still ends the match, with empty data
		payload = {}
	end
	if peer.cxId ~= self.ownerCxId then
		-- Only the owner may end the match; but the successor may have lost the owner first
		if peer.cxId == self:_successorCxId() then
			self:_log("holding END_MATCH from net id " .. peer.netId .. " until it is the owner here too")
			self.pendingEndMatchFrom = peer.cxId
			self.pendingEndMatch = payload
		else
			self:_log("ignored END_MATCH from net id " .. peer.netId .. ", which is not the owner")
		end
		return
	end
	self:_raiseEndMatch(payload, peer.lastHeardMs, true)
end

function Mesh:_raiseEndMatch(payload, nowMs, fromPeer)
	self.matchEnded = true
	-- brainCloud's lobby owner reports it too, in case the ending owner's RTT dropped
	if fromPeer and self:_isLobbyOwner() then
		self:_roomStopped()
	end
	-- Keep acknowledging repeats for a while
	self.lingerUntilMs = nowMs + Mesh.END_MATCH_LINGER_MS
	self.listener.onSystem({ op = "END_MATCH", data = payload })
end

function Mesh:_onOwner(peer, packet)
	if not self:_acknowledge(peer, packet) then
		return
	end
	-- A peer may only name itself, and only as this player's own election would
	if packet:byte(4) ~= peer.netId then
		return
	end
	local owner = self:_peerFor(self.ownerCxId)
	if peer.resumed and self:_resumedOwnerClaim(owner, peer) then
		peer.resumed = false
		self:_setOwner(peer.cxId)
		return
	end
	if not owner or not owner.lost or self:_electedCxId() ~= peer.cxId then
		self:_log("ignored OWNER from net id " .. peer.netId)
		return
	end
	self:_setOwner(peer.cxId)
end

function Mesh:_resumedOwnerClaim(owner, claimant)
	if owner == claimant then
		return true
	end
	if self:_isOwner() then
		return claimant.netId < self.myNetId
	end
	if not owner or owner.lost or not owner.connected then
		return true
	end
	return claimant.netId < owner.netId
end

function Mesh:_onControlAck(peer, packet)
	local id = packet:sub(2, 3)
	for _, c in ipairs(self.controls) do
		if c.packet:sub(2, 3) == id then
			for j = #c.awaiting, 1, -1 do
				if c.awaiting[j] == peer then
					table.remove(c.awaiting, j)
				end
			end
		end
	end
end

--- Acknowledges a control packet; true the first time it's seen.
function Mesh:_acknowledge(peer, packet)
	self:_sendTo(peer, string.char(Mesh.CONTROL_ACK) .. packet:sub(2, 3))
	local id = packet:sub(2, 3)
	for _, seen in ipairs(peer.controlsSeen) do
		if seen == id then
			return false
		end
	end
	peer.controlsSeen[#peer.controlsSeen + 1] = id
	if #peer.controlsSeen > MAX_CONTROLS_SEEN then
		table.remove(peer.controlsSeen, 1)
	end
	return true
end

-- PEERS AND OWNER

function Mesh:_stopIfLastToLeave()
	if not self:_everyPeerLost() or not self.lastLossGraceful then
		return
	end
	-- Of players leaving together, only the lowest net id reports it
	for _, peer in ipairs(self.peers) do
		if peer.leftWithThisPlayer and peer.netId < self.myNetId then
			return
		end
	end
	self:_roomStopped()
end

function Mesh:_onLeftTogether(peer, nowMs)
	peer.lost = true
	peer.leftGracefully = true
	peer.epochAtLoss = peer.addressEpochCount
	peer.leftWithThisPlayer = true
	self.lastLossGraceful = true
	if not self:_everyPeerLost() then
		return
	end
	self:_stopIfLastToLeave()
	self.lingerUntilMs = nowMs
end

function Mesh:_lose(peer, reason, graceful, nowMs)
	if peer.lost then
		return
	end
	peer.lost = true
	peer.leftGracefully = graceful
	peer.epochAtLoss = peer.addressEpochCount
	peer.lostAtMs = nowMs
	if graceful and self.leaving then
		peer.leftWithThisPlayer = true
	end
	self.lastLossGraceful = graceful
	self:_log("lost net id " .. peer.netId .. ": " .. reason)
	peer.channel:reset()
	if peer.connected then
		local msg = { op = "DISCONNECT", cxId = peer.cxId }
		addProfileId(msg, "profileId", peer.cxId)
		self.listener.onSystem(msg)
	end
	if peer.cxId == self.ownerCxId then
		-- Certain if the owner left; if it went quiet, this player's own path may have failed
		self.ownershipConfirmed = graceful
		self:_electOwner(nowMs)
	end
end

--- The connected member with the lowest net id; every player computes the same, and the new owner announces itself.
function Mesh:_electOwner(nowMs)
	self.ownerElected = true
	self:_setOwner(self:_electedCxId())
	if self.pendingEndMatchFrom then
		local from, payload = self.pendingEndMatchFrom, self.pendingEndMatch
		self.pendingEndMatchFrom, self.pendingEndMatch = nil, nil
		if from == self.ownerCxId then
			self:_raiseEndMatch(payload, nowMs, true)
			return
		end
	end
	if self:_isOwner() then
		self:_sendControl(Mesh.OWNER, string.char(self.myNetId), nowMs)
		if self.keepAliveMs > 0 then
			self.lastKeepAliveMs = nowMs - self.keepAliveMs
		end
	end
end

function Mesh:_lowestCxId(except)
	local lowest, owner = math.huge, nil
	if self.myCxId ~= except then
		lowest, owner = self.myNetId, self.myCxId
	end
	for _, peer in ipairs(self.peers) do
		if peer.connected and not peer.lost and peer.netId < lowest and peer.cxId ~= except then
			lowest, owner = peer.netId, peer.cxId
		end
	end
	return owner
end

function Mesh:_electedCxId()
	return self:_lowestCxId(nil)
end

function Mesh:_successorCxId()
	return self:_lowestCxId(self.ownerCxId)
end

function Mesh:_peerFor(cxId)
	for _, peer in ipairs(self.peers) do
		if peer.cxId == cxId then
			return peer
		end
	end
	return nil
end

function Mesh:_setOwner(cxId)
	if cxId == self.ownerCxId then
		return
	end
	self.ownerCxId = cxId
	self:_log("the owner is now " .. tostring(cxId))
	local msg = { op = "MIGRATE_OWNER", cxId = cxId }
	addProfileId(msg, "profileId", cxId)
	self.listener.onSystem(msg)
end

return Mesh
