-- ChaCha20-Poly1305 AEAD (RFC 8439) for brainCloud direct connect.
-- Opt-in: copy this file to braincloud/direct/ to let direct connect encrypt (see the README).
-- Needs LuaJIT's bit module.

local okBit, bit = pcall(require, "bit")

local M = { available = okBit and bit ~= nil }
if not M.available then
	return M
end

local band, bxor, rol, tobit = bit.band, bit.bxor, bit.rol, bit.tobit
local byte, char, sub, concat, floor = string.byte, string.char, string.sub, table.concat, math.floor

local function le32(s, i)
	local a, b, c, d = byte(s, i, i + 3)
	return ((d * 256 + c) * 256 + b) * 256 + a
end

local function le32s(n)
	n = n % 4294967296
	return char(n % 256, floor(n / 256) % 256, floor(n / 65536) % 256, floor(n / 16777216) % 256)
end

-- CHACHA20

local x = {}

--- 64 bytes of keystream for key (32 bytes), nonce (12 bytes), block counter.
function M.block(key, nonce, counter)
	local s = {
		tobit(0x61707865), tobit(0x3320646e), tobit(0x79622d32), tobit(0x6b206574),
		tobit(le32(key, 1)), tobit(le32(key, 5)), tobit(le32(key, 9)), tobit(le32(key, 13)),
		tobit(le32(key, 17)), tobit(le32(key, 21)), tobit(le32(key, 25)), tobit(le32(key, 29)),
		tobit(counter), tobit(le32(nonce, 1)), tobit(le32(nonce, 5)), tobit(le32(nonce, 9)),
	}
	for i = 1, 16 do
		x[i] = s[i]
	end
	local function qr(a, b, c, d)
		x[a] = tobit(x[a] + x[b]); x[d] = rol(bxor(x[d], x[a]), 16)
		x[c] = tobit(x[c] + x[d]); x[b] = rol(bxor(x[b], x[c]), 12)
		x[a] = tobit(x[a] + x[b]); x[d] = rol(bxor(x[d], x[a]), 8)
		x[c] = tobit(x[c] + x[d]); x[b] = rol(bxor(x[b], x[c]), 7)
	end
	for _ = 1, 10 do
		qr(1, 5, 9, 13); qr(2, 6, 10, 14); qr(3, 7, 11, 15); qr(4, 8, 12, 16)
		qr(1, 6, 11, 16); qr(2, 7, 12, 13); qr(3, 8, 9, 14); qr(4, 5, 10, 15)
	end
	local out = {}
	for i = 1, 16 do
		out[i] = le32s(x[i] + s[i])
	end
	return concat(out)
end

--- data XOR the keystream from block counter onward.
function M.xor(key, nonce, counter, data)
	local blocks = math.ceil(#data / 64)
	if blocks > 0 and counter + blocks - 1 > 4294967295 then
		error("the block counter would wrap", 0)
	end
	local out = {}
	for b = 0, blocks - 1 do
		local ks = M.block(key, nonce, counter + b)
		local chunk = sub(data, b * 64 + 1, b * 64 + 64)
		local t = {}
		for i = 1, #chunk do
			t[i] = char(bxor(byte(chunk, i), byte(ks, i)))
		end
		out[#out + 1] = concat(t)
	end
	return concat(out)
end

-- POLY1305: 26-bit limbs; each product is split so sums stay exact in doubles

local M26 = 67108864
local M13 = 8192

-- sum(a[i] * b[i]) as (carry, low 26 bits), with a[i] < 2^27 and b[i] < 2^29
local function mulsum(a0, b0, a1, b1, a2, b2, a3, b3, a4, b4, carryIn)
	local lo, hi = carryIn, 0
	local bl, bh
	bl = b0 % M13; bh = (b0 - bl) / M13; lo = lo + a0 * bl; hi = hi + a0 * bh
	bl = b1 % M13; bh = (b1 - bl) / M13; lo = lo + a1 * bl; hi = hi + a1 * bh
	bl = b2 % M13; bh = (b2 - bl) / M13; lo = lo + a2 * bl; hi = hi + a2 * bh
	bl = b3 % M13; bh = (b3 - bl) / M13; lo = lo + a3 * bl; hi = hi + a3 * bh
	bl = b4 % M13; bh = (b4 - bl) / M13; lo = lo + a4 * bl; hi = hi + a4 * bh
	-- total = hi * 2^13 + lo
	local r1 = hi % M13
	local q1 = (hi - r1) / M13
	local inner = r1 * M13 + lo
	local low = inner % M26
	return q1 + (inner - low) / M26, low
end

function M.poly1305(key, msg)
	local r0 = le32(key, 1) % M26
	local r1 = floor(le32(key, 4) / 4) % M26
	local r2 = floor(le32(key, 7) / 16) % M26
	local r3 = floor(le32(key, 10) / 64) % M26
	local r4 = floor(le32(key, 13) / 256) % M26
	-- clamp: r &= 0x0ffffffc0ffffffc0ffffffc0fffffff, in limbs
	r1 = band(r1, 0x3ffff03)
	r2 = band(r2, 0x3ffc0ff)
	r3 = band(r3, 0x3f03fff)
	r4 = band(r4, 0x00fffff)
	local s1, s2, s3, s4 = r1 * 5, r2 * 5, r3 * 5, r4 * 5
	local h0, h1, h2, h3, h4 = 0, 0, 0, 0, 0

	local len = #msg
	local i = 1
	while i <= len do
		local block = sub(msg, i, i + 15)
		local hibit = M26 / 4 -- 1 << 24
		if #block < 16 then
			block = block .. "\1" .. string.rep("\0", 15 - #block)
			hibit = 0
		end
		h0 = h0 + le32(block, 1) % M26
		h1 = h1 + floor(le32(block, 4) / 4) % M26
		h2 = h2 + floor(le32(block, 7) / 16) % M26
		h3 = h3 + floor(le32(block, 10) / 64) % M26
		h4 = h4 + floor(le32(block, 13) / 256) + hibit

		local c, d0, d1, d2, d3, d4
		c, d0 = mulsum(h0, r0, h1, s4, h2, s3, h3, s2, h4, s1, 0)
		c, d1 = mulsum(h0, r1, h1, r0, h2, s4, h3, s3, h4, s2, c)
		c, d2 = mulsum(h0, r2, h1, r1, h2, r0, h3, s4, h4, s3, c)
		c, d3 = mulsum(h0, r3, h1, r2, h2, r1, h3, r0, h4, s4, c)
		c, d4 = mulsum(h0, r4, h1, r3, h2, r2, h3, r1, h4, r0, c)
		d0 = d0 + c * 5
		c = floor(d0 / M26)
		h0 = d0 % M26
		h1, h2, h3, h4 = d1 + c, d2, d3, d4
		i = i + 16
	end

	local c
	c = floor(h1 / M26); h1 = h1 % M26; h2 = h2 + c
	c = floor(h2 / M26); h2 = h2 % M26; h3 = h3 + c
	c = floor(h3 / M26); h3 = h3 % M26; h4 = h4 + c
	c = floor(h4 / M26); h4 = h4 % M26; h0 = h0 + c * 5
	c = floor(h0 / M26); h0 = h0 % M26; h1 = h1 + c

	-- h - p: use it when it doesn't go negative
	local g0 = h0 + 5
	c = floor(g0 / M26); g0 = g0 % M26
	local g1 = h1 + c
	c = floor(g1 / M26); g1 = g1 % M26
	local g2 = h2 + c
	c = floor(g2 / M26); g2 = g2 % M26
	local g3 = h3 + c
	c = floor(g3 / M26); g3 = g3 % M26
	local g4 = h4 + c - M26
	if g4 >= 0 then
		h0, h1, h2, h3, h4 = g0, g1, g2, g3, g4
	end

	local w0 = h0 + (h1 % 64) * M26
	local w1 = floor(h1 / 64) + (h2 % 4096) * 1048576
	local w2 = floor(h2 / 4096) + (h3 % 262144) * 16384
	local w3 = floor(h3 / 262144) + h4 * 256

	local f
	f = w0 + le32(key, 17); local o0 = f % 4294967296; c = floor(f / 4294967296)
	f = w1 + le32(key, 21) + c; local o1 = f % 4294967296; c = floor(f / 4294967296)
	f = w2 + le32(key, 25) + c; local o2 = f % 4294967296; c = floor(f / 4294967296)
	f = w3 + le32(key, 29) + c; local o3 = f % 4294967296
	return le32s(o0) .. le32s(o1) .. le32s(o2) .. le32s(o3)
end

-- AEAD

local function pad16(n)
	local r = n % 16
	return r == 0 and "" or string.rep("\0", 16 - r)
end

local function le64(n)
	return le32s(n % 4294967296) .. le32s(floor(n / 4294967296))
end

local function tag(otk, aad, ct)
	return M.poly1305(otk, aad .. pad16(#aad) .. ct .. pad16(#ct) .. le64(#aad) .. le64(#ct))
end

function M.seal(key, nonce, aad, plaintext)
	aad = aad or ""
	local otk = sub(M.block(key, nonce, 0), 1, 32)
	local ct = M.xor(key, nonce, 1, plaintext)
	return ct .. tag(otk, aad, ct)
end

function M.open(key, nonce, aad, sealed)
	aad = aad or ""
	if #sealed < 16 then
		return nil
	end
	local ct = sub(sealed, 1, #sealed - 16)
	local otk = sub(M.block(key, nonce, 0), 1, 32)
	local expected = tag(otk, aad, ct)
	local given = sub(sealed, -16)
	local d = 0
	for i = 1, 16 do
		d = bit.bor(d, bxor(byte(expected, i), byte(given, i)))
	end
	if d ~= 0 then
		return nil
	end
	return M.xor(key, nonce, 1, ct)
end

return M
