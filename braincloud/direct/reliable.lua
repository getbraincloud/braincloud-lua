-- Reliability for one direct peer link, as the C# RelayReliableChannel with PeerToPeer on: packet ids
-- and resends going out; duplicate dropping and reordering coming in.
-- Packets: RELAY byte, 2-byte flags/channel/packet id, 6-byte player mask (sender's net id in the low byte), data.

local Channel = {}
Channel.__index = Channel

Channel.MAX_PACKET_ID = 0xFFF
Channel.RELIABLE_GIVE_UP_MS = 10000

local MAX_PACKET_ID_HISTORY = 60 * 10
local MAX_PEER_STREAMS = 4096
local MAX_PEER_HELD_PACKETS = 2 * MAX_PACKET_ID_HISTORY
local MAX_RELIABLE_RESEND_INTERVAL = 500
local LOWER = math.floor(Channel.MAX_PACKET_ID * 25 / 100)
local HIGHER = math.floor(Channel.MAX_PACKET_ID * 75 / 100)
local RELIABLE_BIT = 0x8000
local ORDERED_BIT = 0x4000

--- a <= b with 12-bit wraparound
function Channel.packetLE(a, b)
	if a > HIGHER and b <= LOWER then
		return true
	end
	if b > HIGHER and a <= LOWER then
		return false
	end
	return a <= b
end
local packetLE = Channel.packetLE

function Channel.new()
	local self = setmetatable({}, Channel)
	self:reset()
	return self
end

function Channel:reset()
	self.sendPacketId = {}
	self.recvPacketId = {}
	self.reliables = {}
	self.reliableCount = 0
	self.ordered = {}
	self.unorderedSeen = {}
	self.unorderedOrder = {}
	self.unorderedHead = 1
	self.unorderedTail = 0
	self.held = 0
	self.streams = {}
	self.streamCount = 0
end

-- OUTGOING

--- Next packet id for a stream: the header without its packet id.
function Channel:nextPacketId(stream)
	local id = self.sendPacketId[stream] or 0
	self.sendPacketId[stream] = (id + 1) % (Channel.MAX_PACKET_ID + 1)
	return id
end

--- Keeps a reliable packet until acknowledged. ackKey: its 8 header bytes, which an ACK echoes.
function Channel:trackReliable(ackKey, packet, channel, nowMs)
	if not self.reliables[ackKey] then
		self.reliableCount = self.reliableCount + 1
	end
	self.reliables[ackKey] = {
		data = packet,
		firstMs = nowMs,
		lastMs = nowMs,
		interval = channel <= 1 and 50 or (channel == 2 and 150 or 250),
	}
end

function Channel:acknowledge(ackKey)
	if self.reliables[ackKey] then
		self.reliables[ackKey] = nil
		self.reliableCount = self.reliableCount - 1
	end
end

--- Resends what's due; false when a packet has gone unacknowledged too long.
function Channel:processResends(nowMs, send)
	for _, p in pairs(self.reliables) do
		if nowMs - p.firstMs > Channel.RELIABLE_GIVE_UP_MS then
			return false
		end
		if nowMs - p.lastMs > p.interval then
			p.lastMs = nowMs
			p.interval = math.min(math.floor(p.interval * 1.25), MAX_RELIABLE_RESEND_INTERVAL)
			send(p.data)
		end
	end
	return true
end

-- INCOMING

--- Delivers a RELAY packet and any it releases, in order: deliver(netId, packet).
--- Returns false when too many packets are held: drop the link.
function Channel:receive(packet, deliver)
	local hi, lo = packet:byte(2, 3)
	local rh = hi * 256 + lo
	local reliable = rh >= RELIABLE_BIT
	local ordered = math.floor(rh / ORDERED_BIT) % 2 == 1
	local packetId = rh % 4096
	local netId = packet:byte(9)
	-- The header without its packet id: flags, channel and mask
	local stream = string.char(math.floor(hi / 16) * 16) .. packet:sub(4, 9)

	if ordered then
		if not self.streams[stream] then
			if self.streamCount >= MAX_PEER_STREAMS then
				return false
			end
			self.streams[stream] = true
			self.streamCount = self.streamCount + 1
		end
		local prev = self.recvPacketId[stream] or Channel.MAX_PACKET_ID
		if reliable then
			if packetLE(packetId, prev) then
				return true -- a duplicate
			end
			local queue = self.ordered[stream]
			if not queue then
				queue = {}
				self.ordered[stream] = queue
			end
			if packetId ~= (prev + 1) % (Channel.MAX_PACKET_ID + 1) then
				if #queue > MAX_PACKET_ID_HISTORY or self.held >= MAX_PEER_HELD_PACKETS then
					return false
				end
				local at = #queue + 1
				for i, p in ipairs(queue) do
					if p.id == packetId then
						return true
					end
					if packetLE(packetId, p.id) then
						at = i
						break
					end
				end
				table.insert(queue, at, { id = packetId, netId = netId, data = packet })
				self.held = self.held + 1
				return true
			end
			self.recvPacketId[stream] = packetId
			deliver(netId, packet)
			while queue[1] and queue[1].id == (packetId + 1) % (Channel.MAX_PACKET_ID + 1) do
				local p = table.remove(queue, 1)
				self.held = self.held - 1
				packetId = p.id
				self.recvPacketId[stream] = packetId
				deliver(p.netId, p.data)
			end
			return true
		end
		if packetLE(packetId, prev) then
			return true -- out of order unreliable: dropped
		end
		self.recvPacketId[stream] = packetId
	elseif reliable then
		-- A repeated header is a resend whose ACK was lost
		local ackKey = packet:sub(2, 9)
		if self.unorderedSeen[ackKey] then
			return true
		end
		self.unorderedSeen[ackKey] = true
		self.unorderedTail = self.unorderedTail + 1
		self.unorderedOrder[self.unorderedTail] = ackKey
		if self.unorderedTail - self.unorderedHead + 1 > MAX_PACKET_ID_HISTORY then
			self.unorderedSeen[self.unorderedOrder[self.unorderedHead]] = nil
			self.unorderedOrder[self.unorderedHead] = nil
			self.unorderedHead = self.unorderedHead + 1
		end
	end
	deliver(netId, packet)
	return true
end

return Channel
