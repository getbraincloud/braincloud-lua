-- The datagram players send each other when connected directly; byte for byte the C# DirectPacket.
--
-- offset  size  field
--      0     1  FORMAT (0xB1)
--      1     1  sender's net id
--      2     1  receiver's net id
--      3     8  sender's epoch: 4 random bytes for the attempt, then a 4-byte big-endian count
--     11     8  sequence number, big-endian, from 0 within the epoch
--     19     n  packet: encrypted with chacha20-poly1305, unchanged with hmac-sha256
--   19+n    16  authentication tag
--
-- Keys: HKDF-SHA256(pair key, salt "brainCloud direct connect", info = cipher, 0, sender, receiver, epoch).

local ROOT = (...):match("^(.*)%.[^%.]+%.[^%.]+$")
local Crypto = require(ROOT .. ".direct.crypto")

local byte, char, sub = string.byte, string.char, string.sub

local P = {}

P.FORMAT = 0xB1
P.EPOCH_LENGTH = 8
P.HEADER_LENGTH = 19
P.KEY_LENGTH = 32
P.NONCE_LENGTH = 12
P.TAG_LENGTH = 16
P.OVERHEAD = P.HEADER_LENGTH + P.TAG_LENGTH
-- Fits IPv6's 1,280-byte minimum MTU; a full game packet is 1,068 bytes
P.MAX_DATAGRAM_LENGTH = 1232
P.PAIR_KEY_LENGTH = 16
P.CIPHER_CHACHA20_POLY1305 = "chacha20-poly1305"
P.CIPHER_HMAC_SHA256 = "hmac-sha256"

local KEY_SALT = "brainCloud direct connect"

-- CIPHERS

-- hmac-sha256: the packet in the clear, then the first 16 bytes of HMAC-SHA256(header .. packet)
local Hmac = {}
function Hmac.seal(key, _nonce, aad, packet)
	assert(#key == P.KEY_LENGTH, "the key must be 32 bytes")
	return packet .. sub(Crypto.hmac(key, aad .. packet), 1, P.TAG_LENGTH)
end
function Hmac.open(key, _nonce, aad, sealed)
	if #sealed < P.TAG_LENGTH then
		return nil
	end
	local packet = sub(sealed, 1, #sealed - P.TAG_LENGTH)
	local expected = sub(Crypto.hmac(key, aad .. packet), 1, P.TAG_LENGTH)
	if not Crypto.equal(expected, sub(sealed, -P.TAG_LENGTH)) then
		return nil
	end
	return packet
end
P.HmacSha256 = Hmac

-- chacha20-poly1305 only when braincloud/direct/chacha20poly1305.lua is present (see the README)
local chacha
local chachaMissing
do
	local ok, impl = pcall(require, ROOT .. ".direct.chacha20poly1305")
	if ok and type(impl) == "table" and impl.available then
		chacha = impl
	else
		chachaMissing = ok and "the LuaJIT FFI is not available" or "braincloud/direct/chacha20poly1305.lua is not installed"
	end
end
local missingNoteTaken = false

P.Cipher = {}

function P.Cipher.forName(name)
	if name == P.CIPHER_CHACHA20_POLY1305 then
		return chacha
	elseif name == P.CIPHER_HMAC_SHA256 then
		return Crypto.available and Hmac or nil
	end
	return nil
end

--- Replaces the chacha20-poly1305 implementation (nil removes it); for tests.
function P.Cipher.setChaCha20Poly1305(impl)
	chacha = impl
end

function P.Cipher.chaCha20Poly1305()
	return chacha
end

--- Why there's no encryption, the first time it's asked while there is none.
function P.Cipher.takeMissingNote()
	if chacha or missingNoteTaken then
		return nil
	end
	missingNoteTaken = true
	return chachaMissing
end

function P.isSupported(cipher)
	return P.Cipher.forName(cipher) ~= nil
end

--- Ciphers this player can use, most preferred first.
function P.supportedCiphers()
	local names = {}
	for _, name in ipairs({ P.CIPHER_CHACHA20_POLY1305, P.CIPHER_HMAC_SHA256 }) do
		if P.isSupported(name) then
			names[#names + 1] = name
		end
	end
	return names
end

local function implementation(cipher)
	local impl = P.Cipher.forName(cipher)
	if not impl then
		error("unsupported cipher: " .. tostring(cipher), 0)
	end
	return impl
end

local function checkNetId(netId)
	if type(netId) ~= "number" or netId < 0 or netId > 255 or netId ~= math.floor(netId) then
		error("net id " .. tostring(netId), 0)
	end
end
P.checkNetId = checkNetId

local function u32(n)
	return char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local function readU32(s, i)
	local a, b, c, d = byte(s, i, i + 3)
	return ((a * 256 + b) * 256 + c) * 256 + d
end

-- 64-bit sequence as a double (exact up to 2^53, far beyond what a sender reaches) or { hi, lo }
local function u64(n)
	if type(n) == "table" then
		return u32(n[1]) .. u32(n[2])
	end
	return u32(math.floor(n / 4294967296) % 4294967296) .. u32(n % 4294967296)
end

-- KEYS

function P.extractKey(pairKey)
	if type(pairKey) ~= "string" or #pairKey ~= P.PAIR_KEY_LENGTH then
		error("a pair key must be 16 bytes", 0)
	end
	return Crypto.hkdfExtract(KEY_SALT, pairKey)
end

function P.deriveKeyFromExtracted(extracted, cipher, sender, receiver, epoch)
	if not P.isSupported(cipher) then
		error("unsupported cipher: " .. tostring(cipher), 0)
	end
	if type(epoch) ~= "string" or #epoch ~= P.EPOCH_LENGTH then
		error("the epoch must be 8 bytes", 0)
	end
	checkNetId(sender)
	checkNetId(receiver)
	return Crypto.hkdfExpand(extracted, cipher .. "\0" .. char(sender, receiver) .. epoch, P.KEY_LENGTH)
end

function P.deriveKey(pairKey, cipher, sender, receiver, epoch)
	return P.deriveKeyFromExtracted(P.extractKey(pairKey), cipher, sender, receiver, epoch)
end

-- DATAGRAMS

local function nonceFor(header)
	return "\0\0\0\0" .. sub(header, 12, 19)
end

function P.seal(cipher, key, sender, receiver, epoch, sequence, packet)
	checkNetId(sender)
	checkNetId(receiver)
	if type(epoch) ~= "string" or #epoch ~= P.EPOCH_LENGTH then
		error("the epoch must be 8 bytes", 0)
	end
	if #packet > P.MAX_DATAGRAM_LENGTH - P.OVERHEAD then
		error("too long for one datagram: " .. #packet .. " bytes", 0)
	end
	local header = char(P.FORMAT, sender, receiver) .. epoch .. u64(sequence)
	return header .. implementation(cipher).seal(key, nonceFor(header), header, packet)
end

--- sender, receiver, epoch, sequence of a datagram, or nil if it isn't this format.
function P.readHeader(datagram)
	local n = type(datagram) == "string" and #datagram or 0
	if n < P.OVERHEAD or n > P.MAX_DATAGRAM_LENGTH or byte(datagram, 1) ~= P.FORMAT then
		return nil
	end
	local sequence = readU32(datagram, 12) * 4294967296 + readU32(datagram, 16)
	return byte(datagram, 2), byte(datagram, 3), sub(datagram, 4, 11), sequence
end

--- The packet, or nil if it isn't from expectedSender to expectedReceiver or doesn't open.
function P.open(cipher, key, expectedSender, expectedReceiver, datagram)
	local impl = implementation(cipher)
	local sender, receiver = P.readHeader(datagram)
	if not sender or sender ~= expectedSender or receiver ~= expectedReceiver then
		return nil
	end
	local header = sub(datagram, 1, P.HEADER_LENGTH)
	return impl.open(key, nonceFor(header), header, sub(datagram, P.HEADER_LENGTH + 1))
end

function P.randomPrefix()
	return Crypto.randomBytes(4)
end

function P.makeEpoch(prefix, count)
	return sub(prefix, 1, 4) .. u32(count)
end

function P.samePrefix(a, b)
	return sub(a, 1, 4) == sub(b, 1, 4)
end

function P.epochCount(epoch)
	return readU32(epoch, 5)
end

-- REPLAY WINDOW: the highest sequence seen plus the 63 before it, as in DTLS

local ReplayWindow = {}
ReplayWindow.__index = ReplayWindow
ReplayWindow.SIZE = 64

function ReplayWindow.new()
	return setmetatable({ highest = nil, seen = {} }, ReplayWindow)
end

function ReplayWindow:isNew(sequence)
	if self.highest == nil or sequence > self.highest then
		return true
	end
	if self.highest - sequence >= ReplayWindow.SIZE then
		return false
	end
	return not self.seen[sequence]
end

function ReplayWindow:accept(sequence)
	if self.highest == nil or sequence > self.highest then
		self.highest = sequence
		for s in pairs(self.seen) do
			if sequence - s >= ReplayWindow.SIZE then
				self.seen[s] = nil
			end
		end
	end
	if self.highest - sequence < ReplayWindow.SIZE then
		self.seen[sequence] = true
	end
end
P.ReplayWindow = ReplayWindow

-- SENDER: one peer, one epoch, a rising sequence

local Sender = {}
Sender.__index = Sender

function Sender.new(pairKey, cipher, sender, receiver, epoch)
	return setmetatable({
		cipher = cipher,
		sender = sender,
		receiver = receiver,
		epoch = epoch,
		key = P.deriveKey(pairKey, cipher, sender, receiver, epoch),
		nextSequence = 0,
		retired = false,
	}, Sender)
end

function Sender:seal(packet)
	if self.retired then
		error("this sender was replaced by a newer one", 0)
	end
	local sequence = self.nextSequence
	self.nextSequence = sequence + 1
	return P.seal(self.cipher, self.key, self.sender, self.receiver, self.epoch, sequence, packet)
end

function Sender:retire()
	self.retired = true
	self.key = nil
end
P.Sender = Sender

-- RECEIVER: one peer for the whole attempt; only moves forward through epochs

local Receiver = {}
Receiver.__index = Receiver

function Receiver.new(pairKey, cipher, sender, receiver)
	local extracted = P.extractKey(pairKey)
	-- Fails now, not on the first datagram, for a bad cipher or id
	P.deriveKeyFromExtracted(extracted, cipher, sender, receiver, string.rep("\0", P.EPOCH_LENGTH))
	return setmetatable({ extracted = extracted, cipher = cipher, sender = sender, receiver = receiver }, Receiver)
end

function Receiver:open(datagram)
	if self.wiped then
		return nil
	end
	local sender, receiver, epoch, sequence = P.readHeader(datagram)
	if not sender or sender ~= self.sender or receiver ~= self.receiver then
		return nil
	end
	if self.epoch then
		if not P.samePrefix(epoch, self.epoch) then
			return nil
		end
		local count, current = P.epochCount(epoch), P.epochCount(self.epoch)
		if count < current then
			return nil
		end
		if count == current then
			if not self.window:isNew(sequence) then
				return nil
			end
			local packet = P.open(self.cipher, self.key, self.sender, self.receiver, datagram)
			if packet then
				self.window:accept(sequence)
			end
			return packet
		end
	end
	-- First or later epoch: move to it only if a datagram opens with its key
	local key = P.deriveKeyFromExtracted(self.extracted, self.cipher, self.sender, self.receiver, epoch)
	local opened = P.open(self.cipher, key, self.sender, self.receiver, datagram)
	if not opened then
		return nil
	end
	self.epoch = epoch
	self.key = key
	self.window = ReplayWindow.new()
	self.window:accept(sequence)
	return opened
end

function Receiver:wipe()
	self.wiped = true
	self.extracted = nil
	self.key = nil
end
P.Receiver = Receiver

-- SESSION: this player's side of one attempt

local Session = {}
Session.__index = Session

--- pairKeys maps each peer's net id to its 16-byte pair key. prefix is for the tests.
function Session.new(cipher, netId, pairKeys, prefix)
	if not P.isSupported(cipher) then
		error("unsupported cipher: " .. tostring(cipher), 0)
	end
	checkNetId(netId)
	local keys, seen, any = {}, {}, false
	for peer, key in pairs(pairKeys or {}) do
		checkNetId(peer)
		if peer == netId then
			error("this player is not its own peer: net id " .. netId, 0)
		end
		P.extractKey(key)
		if seen[key] then
			error("two peers were given the same pair key", 0)
		end
		seen[key] = true
		keys[peer] = key
		any = true
	end
	if not any then
		error("an attempt needs at least one peer", 0)
	end
	return setmetatable({
		cipher = cipher,
		netId = netId,
		prefix = prefix or P.randomPrefix(),
		count = 0,
		pairKeys = keys,
		senders = {},
		receivers = {},
	}, Session)
end

function Session:isPeer(netId)
	return self.pairKeys[netId] ~= nil
end

function Session:_pairKey(netId)
	local key = self.pairKeys[netId]
	if not key then
		error("net id " .. tostring(netId) .. " is not a peer in this attempt", 0)
	end
	return key
end

function Session:receiverFor(netId)
	local r = self.receivers[netId]
	if not r then
		r = Receiver.new(self:_pairKey(netId), self.cipher, netId, self.netId)
		self.receivers[netId] = r
	end
	return r
end

function Session:_newSender(netId)
	local key = self:_pairKey(netId)
	if self.count >= 4294967295 then
		error("epochs used up for this attempt", 0)
	end
	self.count = self.count + 1
	return Sender.new(key, self.cipher, self.netId, netId, P.makeEpoch(self.prefix, self.count))
end

function Session:senderFor(netId)
	local s = self.senders[netId]
	if not s then
		s = self:_newSender(netId)
		self.senders[netId] = s
	end
	return s
end

--- A new sender in a new epoch, e.g. on a resume; retires the old one.
function Session:restartSender(netId)
	local replacement = self:_newSender(netId)
	local old = self.senders[netId]
	if old then
		old:retire()
	end
	self.senders[netId] = replacement
	return replacement
end

function Session:clear()
	for _, s in pairs(self.senders) do
		s:retire()
	end
	for _, r in pairs(self.receivers) do
		r:wipe()
	end
	self.pairKeys, self.senders, self.receivers = {}, {}, {}
end
P.Session = Session

return P
