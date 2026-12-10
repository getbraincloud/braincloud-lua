-- C# TestStunClient: RFC 5769 vectors, request building, and probes against fake STUN servers on loopback.
return function(T)
	local Stun = require("braincloud.direct.stun")
	local NatProbe = require("braincloud.direct.nat_probe")
	local Platform = require("braincloud.platform.core")
	local socket = Platform.socket
	local function H(s)
		return T.unhex((s:gsub(" ", "")))
	end
	local TX = H("b7 e7 a7 01 bc 34 d6 86 fa 87 df ae")

	local function u16(n)
		return string.char(math.floor(n / 256) % 256, n % 256)
	end

	local function response(attrs, fingerprint, tx)
		local body = #attrs + (fingerprint and 8 or 0)
		local msg = H("01 01") .. u16(body) .. H("21 12 a4 42") .. (tx or TX) .. attrs
		if fingerprint then
			local crc = Stun.fingerprint(msg, #msg)
			msg = msg .. H("80 28 00 04")
			msg = msg .. string.char(math.floor(crc / 16777216) % 256, math.floor(crc / 65536) % 256, math.floor(crc / 256) % 256, crc % 256)
		end
		return msg
	end

	T.test("Stun.Fingerprint_MatchesRfc5769SampleRequest", function()
		local req = H("00 01 00 58 21 12 a4 42 b7 e7 a7 01 bc 34 d6 86 fa 87 df ae 80 22 00 10 53 54 55 4e 20 74 65 73 74 20 63 6c 69 65 6e 74 " ..
			"00 24 00 04 6e 00 01 ff 80 29 00 08 93 2f f9 b1 51 26 3b 36 00 06 00 09 65 76 74 6a 3a 68 36 76 59 20 20 20 " ..
			"00 08 00 14 9a ea a7 0c bf d8 cb 56 78 1e f2 b5 b2 d3 f2 49 c1 b5 71 a2 80 28 00 04 e5 7a 3b cf")
		T.eq(Stun.fingerprint(req, #req - 8), 0xe57a3bcf)
	end)

	T.test("Stun.ParseResponse_Rfc5769Ipv4Address_AndFingerprint", function()
		local ip, port = Stun.parseResponse(response(H("00 20 00 08 00 01 a1 47 e1 12 a6 43")), TX)
		T.eq(ip, "192.0.2.1")
		T.eq(port, 32853)
		ip = Stun.parseResponse(response(H("00 20 00 08 00 01 a1 47 e1 12 a6 43"), true), TX)
		T.eq(ip, "192.0.2.1")
		local bad = response(H("00 20 00 08 00 01 a1 47 e1 12 a6 43"), true)
		bad = bad:sub(1, -2) .. string.char((bad:byte(-1) + 1) % 256)
		local _, err = Stun.parseResponse(bad, TX)
		T.ok(err and err:find("FINGERPRINT"), tostring(err))
	end)

	T.test("Stun.ParseResponse_RejectsWhatIsNotOurAnswer", function()
		local good = response(H("00 20 00 08 00 01 a1 47 e1 12 a6 43"))
		T.ok(Stun.parseResponse(good, TX))
		T.eq(Stun.parseResponse(good, H("00 00 00 00 00 00 00 00 00 00 00 00")), nil, "another transaction")
		T.eq(Stun.parseResponse(H("01 11") .. good:sub(3), TX), nil, "an error response")
		T.eq(Stun.parseResponse(good:sub(1, 19), TX), nil, "short")
		T.eq(Stun.parseResponse(good .. "\0\0\0\0", TX), nil, "length mismatch")
		T.eq(Stun.parseResponse(response(""), TX), nil, "no mapped address")
	end)

	T.test("Stun.BuildRequest_TokenFirstAndPadded", function()
		local token = string.rep("t", 48)
		local msg = Stun.buildRequest(TX, token)
		T.eq(T.hex(msg:sub(1, 8)), "000100342112a442")
		T.eq(T.hex(msg:sub(21, 24)), "bc010030")
		msg = Stun.buildRequest(TX, H("01 02 03 04 05"))
		T.eq(T.hex(msg:sub(3, 4)), "000c", "the message length counts the padding")
		T.eq(T.hex(msg:sub(21, 24)), "bc010005", "the attribute length does not")
		T.eq(T.hex(msg:sub(25)), "0102030405000000")
		T.eq(T.hex(Stun.buildRequest(TX, nil):sub(1, 8)), "000100002112a442")
	end)

	-- Fake STUN servers on loopback: each answers with the mapped address it's given (or the real source)
	local function fakeServer(mapped, opts)
		local udp = socket.udp()
		udp:setsockname("127.0.0.1", 0)
		udp:settimeout(0)
		local _, port = udp:getsockname()
		local server = { udp = udp, port = tonumber(port), answered = 0, tokens = {}, drop = opts and opts.drop or 0 }
		function server.pump()
			while true do
				local data, ip, p = udp:receivefrom()
				if not data then
					return
				end
				local tx = data:sub(9, 20)
				if #data > 24 then
					server.tokens[#server.tokens + 1] = data:sub(25, 24 + data:byte(23) * 256 + data:byte(24))
				end
				if server.drop > 0 then
					server.drop = server.drop - 1
				else
					local mip, mport = mapped and mapped[1] or ip, mapped and mapped[2] or p
					local a, b, c, d = mip:match("(%d+)%.(%d+)%.(%d+)%.(%d+)")
					local x = bit.bxor
					local attr = H("00 20 00 08 00 01") .. u16(x(mport, 0x2112)) ..
						string.char(x(tonumber(a), 0x21), x(tonumber(b), 0x12), x(tonumber(c), 0xA4), x(tonumber(d), 0x42))
					udp:sendto(response(attr, true, tx), ip, p)
					server.answered = server.answered + 1
				end
			end
		end
		return server
	end

	local function runProbe(servers, token, attempts, timeout)
		local udp = socket.udp()
		udp:setsockname("127.0.0.1", 0)
		udp:settimeout(0)
		local list = {}
		for _, s in ipairs(servers) do
			list[#list + 1] = { "127.0.0.1", s.port }
		end
		local probe = Stun.newProbe(udp, list, token, attempts or 3, timeout or 100)
		local deadline = socket.gettime() + 5
		while socket.gettime() < deadline do
			for _, s in ipairs(servers) do
				s.pump()
			end
			probe:receive()
			if probe:update(socket.gettime() * 1000) then
				break
			end
			socket.sleep(0.002)
		end
		udp:close()
		return probe:getResults()
	end

	T.test("Stun.Probe_SamePublicAddress_IsEim_DifferentPorts_IsApdm", function()
		local a, b = fakeServer({ "203.0.113.9", 4000 }), fakeServer({ "203.0.113.9", 4000 })
		T.eq(Stun.classifyMapping(runProbe({ a, b })), "eim")
		local c, d = fakeServer({ "203.0.113.9", 4000 }), fakeServer({ "203.0.113.9", 4001 })
		T.eq(Stun.classifyMapping(runProbe({ c, d })), "apdm")
		local e = fakeServer({ "203.0.113.9", 4000 })
		T.eq(Stun.classifyMapping(runProbe({ e })), "unknown")
	end)

	T.test("Stun.Probe_ResendsAfterALostRequest_AndSendsTheToken", function()
		local s = fakeServer(nil, { drop = 1 })
		local r = runProbe({ s }, "tok123")
		T.eq(r[1].ip, "127.0.0.1")
		T.eq(s.tokens[1], "tok123")
		T.ok(#s.tokens >= 2, "resent")
	end)

	T.test("Stun.Probe_NoAnswer_SaysSo", function()
		local s = fakeServer(nil, { drop = 99 })
		local r = runProbe({ s }, nil, 2, 30)
		T.ok(r[1].error and r[1].error:find("no reply"), tostring(r[1].error))
	end)

	-- NAT PROBE

	local function natProbe(stunServers)
		local sent = {}
		local client = { isAuthenticated = function() return true end }
		local p = NatProbe.new(client)
		p.sendForTests = function(service, op, data, cb)
			sent[#sent + 1] = { service = service, op = op, data = data, cb = cb }
		end
		p:setStunSection({ host = "stun.test", port = 3478, token = "dG9r" })
		p._stunServers = stunServers
		return p, sent
	end

	local function pumpProbe(p, servers)
		local deadline = socket.gettime() + 5
		while p.test and socket.gettime() < deadline do
			for _, s in ipairs(servers) do
				s.pump()
			end
			p:update()
			socket.sleep(0.002)
		end
	end

	T.test("NatProbe.ReportsOncePerConnection_OnlyAfterConnected_WithNoAddress", function()
		local a, b = fakeServer({ "203.0.113.9", 4000 }), fakeServer({ "203.0.113.9", 4000 })
		local p, sent = natProbe({ { "127.0.0.1", a.port }, { "127.0.0.1", b.port } })
		p:setEnabled(true)
		T.eq(#sent, 0, "nothing before RTT connects")
		p:onRttConnected()
		pumpProbe(p, { a, b })
		T.eq(#sent, 1)
		T.eq(sent[1].service, "rttRegistration")
		T.eq(sent[1].op, "SET_NAT_INFO")
		local info = sent[1].data.natInfo
		T.eq(info.v, 1)
		T.eq(info.mapping, "eim", p.lastReport.detail)
		T.eq(info.udp, true)
		T.eq(table.concat(info.crypto, ","), "chacha20-poly1305,hmac-sha256")
		local text = require("braincloud.lib.json").encode(sent[1].data)
		T.ok(not text:find("203.0.113.9", 1, true) and not text:find("127.0.0.1", 1, true), "no address: " .. text)
		T.eq(p.state, "Sent")
		sent[1].cb(true, {})
		T.eq(p.state, "Accepted")
		p:update()
		T.eq(#sent, 1, "once per connection")
	end)

	T.test("NatProbe.NotEnabled_SendsNothing_TurnedOffWithdraws_AndOnAgainTestsAgain", function()
		local a, b = fakeServer(nil), fakeServer(nil)
		local p, sent = natProbe({ { "127.0.0.1", a.port }, { "127.0.0.1", b.port } })
		p:onRttConnected()
		pumpProbe(p, { a, b })
		T.eq(#sent, 0, "not enabled")
		p:setEnabled(true)
		pumpProbe(p, { a, b })
		T.eq(#sent, 1)
		p:setEnabled(false)
		T.eq(#sent, 2, "withdrawn")
		T.eq(sent[2].data.natInfo.mapping, "unknown")
		T.eq(sent[2].data.natInfo.udp, false)
		T.eq(p.state, "None")
		p:setEnabled(true)
		pumpProbe(p, { a, b })
		T.eq(#sent, 3, "tested again")
	end)

	T.test("NatProbe.ResultForAnEarlierConnection_IsDropped", function()
		local a, b = fakeServer(nil), fakeServer(nil)
		local p, sent = natProbe({ { "127.0.0.1", a.port }, { "127.0.0.1", b.port } })
		p:setEnabled(true)
		p:onRttConnected()
		p:onRttDisconnected()
		pumpProbe(p, { a, b })
		T.eq(#sent, 0)
		p:setEnabled(false)
		T.eq(#sent, 0, "nothing to withdraw while disconnected")
	end)

	T.test("NatProbe.Ipv6OnlyStunHost_ReportsUnknownAndSaysWhy", function()
		local p, sent = natProbe({})
		p.stunIpv6Only = true
		p:setEnabled(true)
		p:onRttConnected()
		T.eq(#sent, 1)
		T.eq(sent[1].data.natInfo.mapping, "unknown")
		T.ok(p.lastReport.detail:find("IPv6"), p.lastReport.detail)
	end)
end
