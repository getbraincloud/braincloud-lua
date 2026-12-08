-- C# TestDirectCrypto, vectors as-is.
return function(T)
	local Crypto = require("braincloud.direct.crypto")
	local P = require("braincloud.direct.packet")
	local Chacha = require("braincloud.direct.chacha20poly1305")
	local H, hex, seq = T.unhex, T.hex, T.seq

	local PAIR_KEY = seq(0, 16)
	local EPOCH = seq(0x10, 8)
	local KEY_0_TO_1 = "2204a6dd79af04b43d319cab844520fd9406438526448b81e075b7198e9e45c1"
	local KEY_1_TO_0 = "4ffdc8cbd25c2fd112b06daae019d3871bab182bbd2d35562ed4304483feb29f"
	local KEY_3_TO_7 = "2ccba3754420ea1da0c41b9b6bf6525dc83c3852878cfc6f0f8e9ff8ff791773"
	local KEY_0_TO_1_OTHER_EPOCH = "c13baac947ab539a2a24c90ab1522c86f9112d6e40e35310d193df201d7fff75"
	local PUNCH_DATAGRAM = "b100011011121314151617000000000000000519918d80a24f673f459f5f353173c9685a6e6e2e40"
	local PUNCH = string.char(16, 0, 0, 0, 1)
	local KEY_HMAC_0_TO_1 = "0c3cf0a6686f46f4848d36128969a1bc1ca024809751e8ba972b2d4f42552732"
	local PUNCH_DATAGRAM_HMAC = "b100011011121314151617000000000000000510000000018b81b3f2d111c7a9e48463375ac28c13"
	local CHACHA, HMAC = P.CIPHER_CHACHA20_POLY1305, P.CIPHER_HMAC_SHA256

	T.test("Crypto.Sha256_KnownAnswers", function()
		T.eq(hex(Crypto.sha256("")), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
		T.eq(hex(Crypto.sha256("abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
		T.eq(hex(Crypto.sha256("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")),
			"248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
		T.eq(hex(Crypto.sha256(string.rep("a", 1000000))), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
	end)

	T.test("Crypto.Sha256_EveryLengthAcrossBlockBoundaries", function()
		-- Against the system's shasum, where there is one
		local p = io.popen("command -v shasum || command -v sha256sum")
		local tool = p and p:read("*l")
		if p then
			p:close()
		end
		if not tool or tool == "" then
			return
		end
		local cmd = tool:find("shasum") and (tool .. " -a 256") or tool
		for len = 0, 140, 7 do
			local data = seq(len, len)
			local f = io.open("/tmp/bc_direct_sha.bin", "wb")
			f:write(data)
			f:close()
			local q = io.popen(cmd .. " /tmp/bc_direct_sha.bin")
			local want = q:read("*l"):match("^(%x+)")
			q:close()
			T.eq(hex(Crypto.sha256(data)), want, "length " .. len)
		end
		os.remove("/tmp/bc_direct_sha.bin")
	end)

	T.test("Crypto.Hmac_Rfc4231", function()
		T.eq(hex(Crypto.hmac(string.rep("\11", 20), "Hi There")), "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
		T.eq(hex(Crypto.hmac("Jefe", "what do ya want for nothing?")), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
		T.eq(hex(Crypto.hmac(string.rep("\170", 131), "Test Using Larger Than Block-Size Key - Hash Key First")),
			"60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
	end)

	T.test("Crypto.Hkdf_Rfc5869_TestCases1To3", function()
		T.eq(hex(Crypto.hkdf(H("000102030405060708090a0b0c"), H("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"), H("f0f1f2f3f4f5f6f7f8f9"), 42)),
			"3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
		T.eq(hex(Crypto.hkdf(seq(0x60, 80), seq(0x00, 80), seq(0xb0, 80), 82)),
			"b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87")
		T.eq(hex(Crypto.hkdf("", H("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"), "", 42)),
			"8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
	end)

	T.test("Crypto.ChaCha20_BlockFunction_Rfc8439_2_3_2", function()
		T.eq(hex(Chacha.block(seq(0, 32), H("000000090000004a00000000"), 1)),
			"10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4ed2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e")
	end)

	T.test("Crypto.ChaCha20_Encryption_Rfc8439_2_4_2", function()
		local pt = H("4c616469657320616e642047656e746c656d656e206f662074686520636c617373206f66202739393a204966204920636f756c64206f6666657220796f75206f6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73637265656e20776f756c642062652069742e")
		T.eq(hex(Chacha.xor(seq(0, 32), H("000000000000004a00000000"), 1, pt)),
			"6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0bf91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d807ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab77937365af90bbf74a35be6b40b8eedf2785e42874d")
	end)

	T.test("Crypto.Poly1305_Rfc8439", function()
		T.eq(hex(Chacha.poly1305(H("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b"), "Cryptographic Forum Research Group")),
			"a8061dc1305136c6c22b8baf0c0127a9")
		local vectors = {
			{ "0000000000000000000000000000000000000000000000000000000000000000", string.rep("00", 64), "00000000000000000000000000000000" },
			{ "1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0", "2754776173206272696c6c69672c20616e642074686520736c6974687920746f7665730a446964206779726520616e642067696d626c6520696e2074686520776162653a0a416c6c206d696d737920776572652074686520626f726f676f7665732c0a416e6420746865206d6f6d65207261746873206f757467726162652e", "4541669a7eaaee61e708dc7cbcc5eb62" },
			{ "0200000000000000000000000000000000000000000000000000000000000000", "ffffffffffffffffffffffffffffffff", "03000000000000000000000000000000" },
			{ "02000000000000000000000000000000ffffffffffffffffffffffffffffffff", "02000000000000000000000000000000", "03000000000000000000000000000000" },
			{ "0100000000000000000000000000000000000000000000000000000000000000", "fffffffffffffffffffffffffffffffff0ffffffffffffffffffffffffffffff11000000000000000000000000000000", "05000000000000000000000000000000" },
			{ "0100000000000000000000000000000000000000000000000000000000000000", "fffffffffffffffffffffffffffffffffbfefefefefefefefefefefefefefefe01010101010101010101010101010101", "00000000000000000000000000000000" },
			{ "0200000000000000000000000000000000000000000000000000000000000000", "fdffffffffffffffffffffffffffffff", "faffffffffffffffffffffffffffffff" },
			{ "0100000000000000040000000000000000000000000000000000000000000000", "e33594d7505e43b900000000000000003394d7505e4379cd01000000000000000000000000000000000000000000000001000000000000000000000000000000", "14000000000000005500000000000000" },
			{ "0100000000000000040000000000000000000000000000000000000000000000", "e33594d7505e43b900000000000000003394d7505e4379cd010000000000000000000000000000000000000000000000", "13000000000000000000000000000000" },
		}
		for i, v in ipairs(vectors) do
			T.eq(hex(Chacha.poly1305(H(v[1]), H(v[2]))), v[3], "vector " .. i)
		end
	end)

	T.test("Crypto.Aead_Seal_Rfc8439_2_8_2", function()
		local pt = H("4c616469657320616e642047656e746c656d656e206f662074686520636c617373206f66202739393a204966204920636f756c64206f6666657220796f75206f6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73637265656e20776f756c642062652069742e")
		T.eq(hex(Chacha.seal(H("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"), H("070000004041424344454647"), H("50515253c0c1c2c3c4c5c6c7"), pt)),
			"d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116" .. "1ae10b594f09e26a7e902ecbd0600691")
	end)

	T.test("Crypto.Aead_AnyChangedByteIsRefused_AndRoundTrips", function()
		local key, nonce, aad, pt = seq(1, 32), seq(100, 12), seq(200, 7), seq(50, 40)
		local sealed = Chacha.seal(key, nonce, aad, pt)
		T.eq(Chacha.open(key, nonce, aad, sealed), pt)
		for i = 1, #sealed do
			local b = sealed:byte(i)
			local changed = sealed:sub(1, i - 1) .. string.char((b + 1) % 256) .. sealed:sub(i + 1)
			T.eq(Chacha.open(key, nonce, aad, changed), nil, "byte " .. i)
		end
		for len = 0, 200, 13 do
			local d = seq(len, len)
			T.eq(Chacha.open(key, nonce, "", Chacha.seal(key, nonce, "", d)), d, "length " .. len)
		end
	end)

	T.test("Packet.DeriveKey_FixedValues", function()
		T.eq(hex(P.deriveKey(PAIR_KEY, CHACHA, 0, 1, EPOCH)), KEY_0_TO_1)
		T.eq(hex(P.deriveKey(PAIR_KEY, CHACHA, 1, 0, EPOCH)), KEY_1_TO_0)
		T.eq(hex(P.deriveKey(PAIR_KEY, CHACHA, 3, 7, EPOCH)), KEY_3_TO_7)
		T.eq(hex(P.deriveKey(PAIR_KEY, CHACHA, 0, 1, seq(0x20, 8))), KEY_0_TO_1_OTHER_EPOCH)
		T.eq(hex(P.deriveKey(PAIR_KEY, HMAC, 0, 1, EPOCH)), KEY_HMAC_0_TO_1)
	end)

	T.test("Packet.Seal_FixedDatagrams", function()
		T.eq(hex(P.seal(CHACHA, H(KEY_0_TO_1), 0, 1, EPOCH, 5, PUNCH)), PUNCH_DATAGRAM)
		T.eq(hex(P.seal(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, EPOCH, 5, PUNCH)), PUNCH_DATAGRAM_HMAC)
		T.eq(P.OVERHEAD, 35)
		T.eq(P.open(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, H(PUNCH_DATAGRAM_HMAC)), PUNCH)
		T.eq(P.open(CHACHA, H(KEY_0_TO_1), 0, 1, H(PUNCH_DATAGRAM)), PUNCH)
	end)

	T.test("Packet.AFullSizeDatagram_MatchesTheFixedValues", function()
		local body = {}
		for i = 0, 1023 do
			body[#body + 1] = string.char(i % 256)
		end
		local packet = string.char(2, 0xd1, 0x23, 0x40, 0, 0, 0, 0, 0) .. table.concat(body)
		local cases = {
			{ HMAC, "92f1d6b388acb8089b2bc4875aae5d1e805a59a85311f88d4c2fc11acefccae9", "e6be093c0d74a1aa68484a5b009c2279" },
			{ CHACHA, "6e7704334254948a33fc33d70fce8ff6e9f6da23bbe812ee28b0d05012b5e1dc", "af8efa21e96fc8e5d60c9bf5d1974461" },
		}
		for _, c in ipairs(cases) do
			local key = P.deriveKey(PAIR_KEY, c[1], 0, 1, EPOCH)
			local d = P.seal(c[1], key, 0, 1, EPOCH, { 0x01020304, 0x05060708 }, packet)
			T.eq(#d, 1068)
			T.eq(hex(Crypto.sha256(d)), c[2], c[1])
			T.eq(hex(d:sub(-16)), c[3], c[1])
			T.eq(P.open(c[1], key, 0, 1, d), packet)
		end
	end)

	T.test("Packet.Seal_SequenceIsBigEndianInTheHeader", function()
		local d = P.seal(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, EPOCH, { 0x01020304, 0x05060708 }, "")
		T.eq(hex(d:sub(1, 19)), "b10001" .. "1011121314151617" .. "0102030405060708")
	end)

	T.test("Packet.Open_RefusesOtherIdsKeysAndAnyChange", function()
		for _, cipher in ipairs({ HMAC, CHACHA }) do
			local k01 = P.deriveKey(PAIR_KEY, cipher, 0, 1, EPOCH)
			local d = P.seal(cipher, k01, 0, 1, EPOCH, 5, PUNCH)
			T.eq(P.open(cipher, k01, 0, 2, d), nil)
			T.eq(P.open(cipher, k01, 3, 1, d), nil)
			T.eq(P.open(cipher, P.deriveKey(PAIR_KEY, cipher, 1, 0, EPOCH), 0, 1, d), nil)
			for i = 1, #d do
				local changed = d:sub(1, i - 1) .. string.char(bit.bxor(d:byte(i), 1)) .. d:sub(i + 1)
				T.eq(P.open(cipher, k01, 0, 1, changed), nil, cipher .. " byte " .. i)
			end
		end
	end)

	T.test("Packet.DeriveKey_RefusesBadInput", function()
		T.throws(function() P.deriveKey(PAIR_KEY, "aes-128-gcm", 0, 1, EPOCH) end)
		T.throws(function() P.deriveKey(seq(0, 4), HMAC, 0, 1, EPOCH) end)
		T.throws(function() P.deriveKey(PAIR_KEY, HMAC, 0, 1, seq(0, 7)) end)
		T.throws(function() P.deriveKey(PAIR_KEY, HMAC, 0, 256, EPOCH) end)
		T.throws(function() P.deriveKey(PAIR_KEY, nil, 0, 1, EPOCH) end)
		T.throws(function() P.Session.new(nil, 0, { [1] = PAIR_KEY }) end)
	end)

	T.test("Packet.LongestDatagramIsTheMaximum", function()
		local most = P.MAX_DATAGRAM_LENGTH - P.OVERHEAD
		local key = H(KEY_HMAC_0_TO_1)
		T.eq(#P.seal(HMAC, key, 0, 1, EPOCH, 0, string.rep("\0", most)), P.MAX_DATAGRAM_LENGTH)
		T.throws(function() P.seal(HMAC, key, 0, 1, EPOCH, 0, string.rep("\0", most + 1)) end)
	end)

	T.test("Packet.SenderAndReceiver_EachOnce_AndOnlyForward", function()
		for _, cipher in ipairs({ HMAC, CHACHA }) do
			local prefix = seq(0xA0, 4)
			local r = P.Receiver.new(PAIR_KEY, cipher, 0, 1)
			local s1 = P.Sender.new(PAIR_KEY, cipher, 0, 1, P.makeEpoch(prefix, 1))
			local a, b = s1:seal(PUNCH), s1:seal(PUNCH)
			T.eq(r:open(b), PUNCH, "out of order is fine")
			T.eq(r:open(a), PUNCH)
			T.eq(r:open(a), nil, "a repeat")
			local s2 = P.Sender.new(PAIR_KEY, cipher, 0, 1, P.makeEpoch(prefix, 2))
			T.eq(r:open(s2:seal(PUNCH)), PUNCH, "a later epoch")
			T.eq(r:open(s1:seal(PUNCH)), nil, "an earlier epoch")
			local other = P.Sender.new(PAIR_KEY, cipher, 0, 1, P.makeEpoch(seq(0xB0, 4), 9))
			T.eq(r:open(other:seal(PUNCH)), nil, "another prefix")
		end
	end)

	T.test("Packet.Session_EpochsRiseAndRestartRetires", function()
		local s = P.Session.new(HMAC, 0, { [1] = PAIR_KEY, [2] = seq(1, 16) })
		local a = s:senderFor(1)
		T.ok(s:senderFor(1) == a)
		local b = s:restartSender(1)
		T.throws(function() a:seal(PUNCH) end)
		T.ok(P.epochCount(b.epoch) > P.epochCount(a.epoch))
		T.ok(P.samePrefix(a.epoch, b.epoch))
		T.throws(function() P.Session.new(HMAC, 0, { [1] = PAIR_KEY, [2] = PAIR_KEY }) end, "a shared pair key")
		T.throws(function() P.Session.new(HMAC, 0, { [0] = PAIR_KEY }) end, "itself")
		T.throws(function() P.Session.new(HMAC, 0, {}) end, "no peers")
	end)

	T.test("Packet.ReplayWindow", function()
		local w = P.ReplayWindow.new()
		T.ok(w:isNew(0)); w:accept(0); T.ok(not w:isNew(0))
		w:accept(10); T.ok(w:isNew(5)); w:accept(5); T.ok(not w:isNew(5)); T.ok(w:isNew(11))
		w:accept(100)
		T.ok(not w:isNew(100 - 64), "too old")
		T.ok(w:isNew(100 - 63), "oldest in the window")
		T.ok(not w:isNew(10))
	end)

	T.test("Packet.SupportedCiphers", function()
		T.eq(table.concat(P.supportedCiphers(), ","), "chacha20-poly1305,hmac-sha256")
		local saved = P.Cipher.chaCha20Poly1305()
		P.Cipher.setChaCha20Poly1305(nil)
		T.eq(table.concat(P.supportedCiphers(), ","), "hmac-sha256")
		P.Cipher.setChaCha20Poly1305(saved)
	end)
end
