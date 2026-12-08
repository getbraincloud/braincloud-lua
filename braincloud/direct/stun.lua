-- Minimal STUN (RFC 8489) Binding client, as the C# StunClient. The brainCloud STUN service takes its
-- token as the first and only attribute. Probes are non-blocking: feed datagrams in, call update.

local ROOT = (...):match("^(.*)%.[^%.]+%.[^%.]+$")
local Crypto = require(ROOT .. ".direct.crypto")
-- Direct connect needs LuaJIT; callers check Crypto.available first
local okBit, bit = pcall(require, "bit")

local byte, char, sub, floor = string.byte, string.char, string.sub, math.floor

local Stun = {}
if not okBit then
	return Stun
end
local bxor = bit.bxor

Stun.HEADER_LENGTH = 20
Stun.MAGIC_COOKIE = 0x2112A442
Stun.BINDING_REQUEST = 0x0001
Stun.BINDING_SUCCESS = 0x0101
Stun.ATTR_XOR_MAPPED_ADDRESS = 0x0020
Stun.ATTR_FINGERPRINT = 0x8028
Stun.ATTR_TOKEN = 0xBC01
Stun.MAPPING_EIM = "eim"
Stun.MAPPING_APDM = "apdm"
Stun.MAPPING_UNKNOWN = "unknown"

local function u16(n)
	return char(floor(n / 256) % 256, n % 256)
end

local function u32(n)
	return char(floor(n / 16777216) % 256, floor(n / 65536) % 256, floor(n / 256) % 256, n % 256)
end

local function readU16(s, i)
	local a, b = byte(s, i, i + 1)
	return a * 256 + b
end

local function readU32(s, i)
	local a, b, c, d = byte(s, i, i + 3)
	return ((a * 256 + b) * 256 + c) * 256 + d
end

--- A Binding request; the token attribute is padded to 4 bytes, its length field unpadded.
function Stun.buildRequest(transactionId, token)
	local body = ""
	if token then
		local padded = #token + (4 - #token % 4) % 4
		body = u16(Stun.ATTR_TOKEN) .. u16(#token) .. token .. string.rep("\0", padded - #token)
	end
	return u16(Stun.BINDING_REQUEST) .. u16(#body) .. u32(Stun.MAGIC_COOKIE) .. transactionId .. body
end

local CRC = {}
for i = 0, 255 do
	local c = i
	for _ = 1, 8 do
		if bit.band(c, 1) ~= 0 then
			c = bxor(bit.rshift(c, 1), 0xEDB88320)
		else
			c = bit.rshift(c, 1)
		end
	end
	CRC[i] = c
end

--- The FINGERPRINT value for the first length bytes of a message.
function Stun.fingerprint(msg, length)
	local c = -1
	for i = 1, length do
		c = bxor(CRC[bit.band(bxor(c, byte(msg, i)), 255)], bit.rshift(c, 8))
	end
	return bxor(bit.bnot(c), 0x5354554E) % 4294967296
end

--- ip, port of the mapped address in a Binding success response, or nil, error.
function Stun.parseResponse(msg, transactionId)
	local n = #msg
	if n < Stun.HEADER_LENGTH then
		return nil, "shorter than a STUN header"
	end
	if readU16(msg, 1) ~= Stun.BINDING_SUCCESS then
		return nil, "not a Binding success response"
	end
	if readU32(msg, 5) ~= Stun.MAGIC_COOKIE then
		return nil, "magic cookie missing"
	end
	if readU16(msg, 3) ~= n - Stun.HEADER_LENGTH then
		return nil, "length field does not match the datagram"
	end
	if sub(msg, 9, 20) ~= transactionId then
		return nil, "transaction id does not match the request"
	end
	local ip, port
	local p = Stun.HEADER_LENGTH + 1
	while p + 3 <= n do
		local t, len = readU16(msg, p), readU16(msg, p + 2)
		local v = p + 4
		if v + len - 1 > n then
			return nil, "attribute runs past the end of the message"
		end
		if t == Stun.ATTR_XOR_MAPPED_ADDRESS and len >= 8 then
			-- IPv4 only (family 1): the socket is IPv4
			if byte(msg, v + 1) == 1 then
				port = bxor(readU16(msg, v + 2), 0x2112)
				ip = string.format("%d.%d.%d.%d", bxor(byte(msg, v + 4), 0x21), bxor(byte(msg, v + 5), 0x12),
					bxor(byte(msg, v + 6), 0xA4), bxor(byte(msg, v + 7), 0x42))
			end
		elseif t == Stun.ATTR_FINGERPRINT and len == 4 then
			if readU32(msg, v) ~= Stun.fingerprint(msg, v - 5) then
				return nil, "FINGERPRINT does not match"
			end
		end
		p = v + len + (4 - len % 4) % 4
	end
	if not ip then
		return nil, "no XOR-MAPPED-ADDRESS in the response"
	end
	return ip, port
end

--- eim when every answer saw the same public address, apdm when not, unknown with fewer than two.
function Stun.classifyMapping(results)
	local first, answered, same = nil, 0, true
	for _, r in ipairs(results) do
		if r.ip then
			answered = answered + 1
			local key = r.ip .. ":" .. r.port
			if not first then
				first = key
			elseif first ~= key then
				same = false
			end
		end
	end
	if answered < 2 then
		return Stun.MAPPING_UNKNOWN
	end
	return same and Stun.MAPPING_EIM or Stun.MAPPING_APDM
end

-- PROBE: every server from one socket, resent with doubling timeouts

local Probe = {}
Probe.__index = Probe

--- servers = { { ip, port }, ... }. Times in ms.
function Stun.newProbe(udp, servers, token, attempts, firstTimeoutMs)
	return setmetatable({
		udp = udp,
		servers = servers,
		token = token,
		attempts = attempts or 3,
		timeout = firstTimeoutMs or 400,
		attempt = 0,
		pending = {},
		results = {},
		sendErrors = {},
		answered = 0,
		done = #servers == 0,
	}, Probe)
end

function Probe:_send(nowMs)
	self.attempt = self.attempt + 1
	local sent = 0
	for i, server in ipairs(self.servers) do
		if not self.results[i] then
			local tx = Crypto.randomBytes(12)
			self.pending[tx] = i
			local ok, err = self.udp:sendto(Stun.buildRequest(tx, self.token), server[1], server[2])
			if ok then
				self.sendErrors[i] = nil
				sent = sent + 1
			else
				self.sendErrors[i] = tostring(err)
			end
		end
	end
	self.deadline = nowMs + self.timeout
	self.timeout = self.timeout * 2
	return sent
end

--- Takes a datagram if it answers one of this probe's requests.
function Probe:onDatagram(data)
	if #data < Stun.HEADER_LENGTH then
		return false
	end
	local i = self.pending[sub(data, 9, 20)]
	if not i or self.results[i] then
		return false
	end
	local ip, portOrErr = Stun.parseResponse(data, sub(data, 9, 20))
	self.results[i] = ip and { ip = ip, port = portOrErr } or { error = portOrErr }
	self.answered = self.answered + 1
	if self.answered >= #self.servers then
		self.done = true
	end
	return true
end

--- Reads the probe's own socket; for a socket nothing else reads.
function Probe:receive()
	for _ = 1, 64 do
		local data = self.udp:receivefrom()
		if not data then
			return
		end
		self:onDatagram(data)
	end
end

--- True once finished.
function Probe:update(nowMs)
	if self.done then
		return true
	end
	if self.attempt == 0 or nowMs >= self.deadline then
		if self.attempt >= self.attempts then
			self.done = true
			return true
		end
		while self.attempt < self.attempts and self:_send(nowMs) == 0 do
			self.deadline = nowMs
		end
		if self.attempt >= self.attempts and self.deadline <= nowMs then
			self.done = true
		end
	end
	return self.done
end

--- One entry per server, in order: { ip, port } or { error, noRoute }.
function Probe:getResults()
	local out = {}
	for i = 1, #self.servers do
		local r = self.results[i]
		if r then
			out[i] = r
		elseif self.sendErrors[i] then
			local e = self.sendErrors[i]:lower()
			out[i] = { error = "could not send to it: " .. self.sendErrors[i], noRoute = e:find("unreachable", 1, true) ~= nil or e:find("not supported", 1, true) ~= nil }
		else
			out[i] = { error = "no reply after " .. self.attempts .. " attempts" }
		end
	end
	return out
end

return Stun
