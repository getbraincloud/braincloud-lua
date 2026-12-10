-- Tests the player's network for direct connect and reports it (rttRegistration SET_NAT_INFO), once per
-- RTT connection. Never sends addresses. As the C# NatProbe, run without threads: update() pumps it.

local ROOT = (...):match("^(.*)%.[^%.]+%.[^%.]+$")
local Platform = require(ROOT .. ".platform.core")
local Crypto = require(ROOT .. ".direct.crypto")
local Packet = require(ROOT .. ".direct.packet")
local json = require(ROOT .. ".lib.json")

local NatProbe = {}
NatProbe.__index = NatProbe

NatProbe.VERSION = 1
NatProbe.State = { NONE = "None", TESTING = "Testing", SENT = "Sent", ACCEPTED = "Accepted", FAILED = "Failed" }

local function nowMs()
	return Platform.now() * 1000
end

--- Why this platform can't connect directly, or nil when it can.
function NatProbe.unsupportedReason()
	local okWeb, Web = pcall(require, ROOT .. ".platform.web")
	if okWeb and Web.available and Web.available() then
		return "browsers have no UDP sockets"
	end
	if not Platform.socket or not Platform.socket.udp then
		return "LuaSocket is not available"
	end
	if not Crypto.available then
		return "direct connect needs LuaJIT"
	end
	return nil
end

--- Up to two IPv4 STUN addresses ({ ip, port }), and whether the host had only IPv6 ones.
function NatProbe.resolve(host, port)
	local socket = Platform.socket
	local servers, seen, anyV6 = {}, {}, false
	local dns = socket and socket.dns
	if dns and dns.getaddrinfo then
		for _, a in ipairs(dns.getaddrinfo(host) or {}) do
			if a.family == "inet6" then
				anyV6 = true
			elseif a.family == "inet" and #servers < 2 and not seen[a.addr] then
				seen[a.addr] = true
				servers[#servers + 1] = { a.addr, port }
			end
		end
	elseif dns then
		local ip, info = dns.toip(host)
		for _, addr in ipairs(info and info.ip or { ip }) do
			if #servers < 2 and addr and not seen[addr] and addr:find("^%d+%.%d+%.%d+%.%d+$") then
				seen[addr] = true
				servers[#servers + 1] = { addr, port }
			end
		end
	end
	return servers, #servers == 0 and anyV6
end

function NatProbe.new(client)
	local self = setmetatable({}, NatProbe)
	self.client = client
	self.enabled = false
	self.rttConnected = false
	self.testedThisConnection = false
	self.testReported = false
	self.generation = 0
	self.withdrawals = 0
	self.state = NatProbe.State.NONE
	self.withdrawalState = NatProbe.State.NONE
	self.lastReport = nil
	return self
end

function NatProbe:_log(msg)
	if self.client and self.client.debug then
		Platform.log("Direct connect: " .. msg)
	end
end

--- Off by default. On while RTT is connected tests now; off withdraws any report sent.
function NatProbe:setEnabled(on)
	on = on == true
	if on and NatProbe.unsupportedReason() then
		on = false
	end
	if on == self.enabled then
		return
	end
	self.enabled = on
	self.generation = self.generation + 1
	if on then
		self:_start()
		return
	end
	self:_stopTest()
	self.testedThisConnection = false
	local reported = self.testReported
	self.testReported = false
	self.lastReport = nil
	self.state = NatProbe.State.NONE
	-- Not after logout: the server drops the report with the connection
	if self.rttConnected and reported and (not self.client or self.client:isAuthenticated()) then
		self:_withdraw()
	end
end

function NatProbe:isEnabled()
	return self.enabled
end

--- The stun section of a REQUEST_CLIENT_CONNECTION response (nil if absent).
function NatProbe:setStunSection(stun)
	self.stunHost, self.stunPort, self.stunToken, self._stunServers = nil, 0, nil, nil
	self.stunSectionReceived = stun ~= nil
	if type(stun) ~= "table" then
		return
	end
	if type(stun.host) == "string" and type(stun.port) == "number" then
		self.stunHost, self.stunPort = stun.host, stun.port
	end
	if type(stun.token) == "string" then
		local okB, base64 = pcall(require, ROOT .. ".lib.base64")
		local ok, token = pcall(base64.decode, stun.token)
		self.stunToken = okB and ok and token or nil
	end
end

--- STUN addresses for this connection, resolved once and shared with the connector.
function NatProbe:stunServers()
	if not self._stunServers and self.stunHost then
		local ok, servers, v6 = pcall(NatProbe.resolve, self.stunHost, self.stunPort)
		self._stunServers = ok and servers or {}
		self.stunIpv6Only = ok and v6 or false
	end
	return self._stunServers or {}
end

function NatProbe:onRttConnected()
	self.generation = self.generation + 1
	self.rttConnected = true
	self.testedThisConnection = false
	self.testReported = false
	self.lastReport = nil
	self.state = NatProbe.State.NONE
	self.withdrawals = self.withdrawals + 1
	self.withdrawalState = NatProbe.State.NONE
	self:_start()
end

function NatProbe:onRttDisconnected()
	self.generation = self.generation + 1
	self.rttConnected = false
	self.testedThisConnection = false
	self.testReported = false
	self:_stopTest()
end

function NatProbe:_stopTest()
	if self.test then
		pcall(self.test.udp.close, self.test.udp)
		self.test = nil
	end
end

function NatProbe:_start()
	if not self.enabled or not self.rttConnected or self.testedThisConnection or not self.stunHost then
		return
	end
	self.testedThisConnection = true
	self.state = NatProbe.State.TESTING
	local servers = self:stunServers()
	if #servers == 0 then
		local detail = self.stunIpv6Only
			and "the STUN host resolves to IPv6 addresses only, so this network looks IPv6-only; direct connect needs IPv4, so this player's lobbies will use the relay"
			or "the STUN host has no IPv4 address"
		self:_finish({ mapping = "unknown", udp = false, detail = detail })
		return
	end
	local udp = Platform.udp4()
	udp:settimeout(0)
	local ok, err = udp:setsockname("0.0.0.0", 0)
	if not ok then
		udp:close()
		self:_finish({ mapping = "unknown", udp = false, detail = "could not open a UDP socket: " .. tostring(err) })
		return
	end
	local Stun = require(ROOT .. ".direct.stun")
	self.test = { udp = udp, probe = Stun.newProbe(udp, servers, self.stunToken, 3, 400), generation = self.generation }
end

--- The report for a probe's results.
function NatProbe.summarize(results)
	local Stun = require(ROOT .. ".direct.stun")
	local answered, noRoute, firstError, public = 0, 0, nil, nil
	for _, r in ipairs(results) do
		if r.ip then
			answered = answered + 1
			public = public or r
		elseif not firstError then
			firstError = r.error
		end
		if r.noRoute then
			noRoute = noRoute + 1
		end
	end
	local detail = answered .. " of " .. #results .. " STUN addresses answered"
	if answered < #results and firstError then
		detail = detail .. "; " .. firstError
	end
	if #results > 0 and noRoute == #results then
		detail = detail .. ". This network has no IPv4 route, so it looks IPv6-only; direct connect needs IPv4, so this player's lobbies will use the relay"
	end
	return { mapping = Stun.classifyMapping(results), udp = answered > 0, public = public, detail = detail }
end

function NatProbe:_finish(report)
	self:_stopTest()
	if not self.rttConnected or not self.enabled then
		return
	end
	self.testReported = true
	self:_send(report)
end

function NatProbe:update()
	local test = self.test
	if not test then
		return
	end
	if test.generation ~= self.generation then
		self:_stopTest()
		return
	end
	test.probe:receive()
	if test.probe:update(nowMs()) then
		self:_finish(NatProbe.summarize(test.probe:getResults()))
	end
end

--- natInfo for SET_NAT_INFO; never holds an address.
function NatProbe.natInfo(report)
	return { v = NatProbe.VERSION, mapping = report.mapping, udp = report.udp == true, crypto = json.array(Packet.supportedCiphers()) }
end

function NatProbe:_send(report)
	local missing = Packet.Cipher.takeMissingNote()
	if missing then
		Platform.log("Direct connect: no encryption, so direct traffic is authenticated only (hmac-sha256): " .. missing)
	end
	self:_log("network report: mapping " .. report.mapping .. ", UDP " .. (report.udp and "works" or "got no answer") ..
		(report.detail and (" (" .. report.detail .. ")") or ""))
	self.lastReport = report
	self.state = NatProbe.State.SENT
	local generation = self.generation
	self:_post(report, "Direct connect network report failed: ", function(accepted)
		if generation == self.generation then
			self.state = accepted and NatProbe.State.ACCEPTED or NatProbe.State.FAILED
		end
	end)
end

function NatProbe:_withdraw()
	self:_log("turned off: withdrawing the network report")
	self.withdrawalState = NatProbe.State.SENT
	self.withdrawals = self.withdrawals + 1
	local withdrawal = self.withdrawals
	self:_post({ mapping = "unknown", udp = false }, "Direct connect network report withdrawal failed: ", function(accepted)
		if withdrawal == self.withdrawals then
			self.withdrawalState = accepted and NatProbe.State.ACCEPTED or NatProbe.State.FAILED
		end
	end)
end

function NatProbe:_post(report, failureLog, answered)
	local send = self.sendForTests or function(service, operation, data, cb)
		self.client:sendRequest(service, operation, data, cb)
	end
	send("rttRegistration", "SET_NAT_INFO", { natInfo = NatProbe.natInfo(report) }, function(ok, result)
		answered(ok)
		if not ok then
			self:_log(failureLog .. tostring(result and result.status) .. " " .. tostring(result and result.reason_code) ..
				" " .. tostring(result and result.status_message))
		end
	end)
end

return NatProbe
