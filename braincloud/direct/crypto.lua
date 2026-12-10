-- SHA-256, HMAC-SHA256 (RFC 2104) and HKDF-SHA256 (RFC 5869) over byte strings.
-- Needs LuaJIT's bit module; LÖVE's native SHA-256 is used for hashing when present.

local okBit, bit = pcall(require, "bit")

local Crypto = {}

Crypto.available = okBit and bit ~= nil
Crypto.HASH_LENGTH = 32
Crypto.BLOCK_LENGTH = 64

if not Crypto.available then
	return Crypto
end

local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local rshift, lshift, ror, tobit = bit.rshift, bit.lshift, bit.ror, bit.tobit
local byte, char, concat = string.byte, string.char, table.concat

local K = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
for i = 1, 64 do
	K[i] = tobit(K[i])
end

local w = {}

local function compress(h, s, o)
	for i = 0, 15 do
		local a, b, c, d = byte(s, o + 4 * i, o + 4 * i + 3)
		w[i] = bor(lshift(a, 24), lshift(b, 16), lshift(c, 8), d)
	end
	for i = 16, 63 do
		local x, y = w[i - 15], w[i - 2]
		local s0 = bxor(ror(x, 7), ror(x, 18), rshift(x, 3))
		local s1 = bxor(ror(y, 17), ror(y, 19), rshift(y, 10))
		w[i] = tobit(w[i - 16] + s0 + w[i - 7] + s1)
	end
	local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
	for i = 0, 63 do
		local t1 = hh + bxor(ror(e, 6), ror(e, 11), ror(e, 25)) + bxor(band(e, f), band(bnot(e), g)) + K[i + 1] + w[i]
		local t2 = bxor(ror(a, 2), ror(a, 13), ror(a, 22)) + bxor(band(a, b), band(a, c), band(b, c))
		hh, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + t2)
	end
	h[1], h[2], h[3], h[4] = tobit(h[1] + a), tobit(h[2] + b), tobit(h[3] + c), tobit(h[4] + d)
	h[5], h[6], h[7], h[8] = tobit(h[5] + e), tobit(h[6] + f), tobit(h[7] + g), tobit(h[8] + hh)
end

local function be32(x)
	return char(band(rshift(x, 24), 255), band(rshift(x, 16), 255), band(rshift(x, 8), 255), band(x, 255))
end

local function luaSha256(s)
	local h = {
		tobit(0x6a09e667), tobit(0xbb67ae85), tobit(0x3c6ef372), tobit(0xa54ff53a),
		tobit(0x510e527f), tobit(0x9b05688c), tobit(0x1f83d9ab), tobit(0x5be0cd19),
	}
	local len = #s
	local bits = len * 8
	local pad = 64 - ((len + 9) % 64)
	if pad == 64 then
		pad = 0
	end
	local hi = math.floor(bits / 4294967296)
	s = s .. "\128" .. string.rep("\0", pad) .. be32(hi) .. be32(bits % 4294967296)
	for o = 1, #s, 64 do
		compress(h, s, o)
	end
	local out = {}
	for i = 1, 8 do
		out[i] = be32(h[i])
	end
	return concat(out)
end

local loveHash = type(love) == "table" and love.data and love.data.hash
local sha256 = luaSha256
if loveHash then
	local ok, v = pcall(loveHash, "sha256", "abc")
	if ok and v == luaSha256("abc") then
		sha256 = function(s)
			return loveHash("sha256", s)
		end
	end
end

Crypto.sha256 = sha256
Crypto.luaSha256 = luaSha256

local function xorPad(key, c)
	local out = {}
	for i = 1, 64 do
		out[i] = char(bxor(byte(key, i) or 0, c))
	end
	return concat(out)
end

function Crypto.hmac(key, data)
	if #key > 64 then
		key = sha256(key)
	end
	return sha256(xorPad(key, 0x5c) .. sha256(xorPad(key, 0x36) .. data))
end

--- HKDF extract; an empty salt means zeros, per the RFC.
function Crypto.hkdfExtract(salt, ikm)
	if salt == nil or salt == "" then
		salt = string.rep("\0", 32)
	end
	return Crypto.hmac(salt, ikm)
end

function Crypto.hkdfExpand(prk, info, length)
	assert(length >= 0 and length <= 255 * 32, "HKDF can give at most 8160 bytes")
	info = info or ""
	local okm, t, counter = {}, "", 1
	local have = 0
	while have < length do
		t = Crypto.hmac(prk, t .. info .. char(counter))
		okm[#okm + 1] = t
		have = have + #t
		counter = counter + 1
	end
	return concat(okm):sub(1, length)
end

function Crypto.hkdf(salt, ikm, info, length)
	return Crypto.hkdfExpand(Crypto.hkdfExtract(salt, ikm), info, length)
end

--- Constant-time compare of two equal-length strings.
function Crypto.equal(a, b)
	if #a ~= #b then
		return false
	end
	local d = 0
	for i = 1, #a do
		d = bor(d, bxor(byte(a, i), byte(b, i)))
	end
	return d == 0
end

-- Windows has no /dev/urandom: RtlGenRandom through the FFI
local winRandom
if jit and jit.os == "Windows" then
	local okFfi, ffi = pcall(require, "ffi")
	if okFfi then
		pcall(ffi.cdef, "int SystemFunction036(void *buffer, unsigned long length);")
		local okLib, advapi = pcall(ffi.load, "advapi32")
		if okLib then
			winRandom = function(n)
				local buf = ffi.new("uint8_t[?]", n)
				if advapi.SystemFunction036(buf, n) ~= 0 then
					return ffi.string(buf, n)
				end
			end
		end
	end
end

--- Cryptographically random bytes: the OS generator where it can be read, else LÖVE's.
local urandom
function Crypto.randomBytes(n)
	if winRandom then
		local s = winRandom(n)
		if s then
			return s
		end
	end
	if urandom == nil then
		urandom = io.open("/dev/urandom", "rb") or false
	end
	if urandom then
		local s = urandom:read(n)
		if s and #s == n then
			return s
		end
	end
	local t = {}
	local rng = type(love) == "table" and love.math and love.math.random
	for i = 1, n do
		t[i] = char(rng and rng(0, 255) or math.random(0, 255))
	end
	return concat(t)
end

return Crypto
