-- Peer certificate hostname check (RFC 6125: subjectAltName only, no CN fallback).
-- Loaded as "ssl.hostcheck" so love.thread HTTP workers can use it too.

local SAN = "2.5.29.17"

local function norm(s)
	return (tostring(s):lower():gsub("%.$", ""))
end

local function dnsMatch(pattern, host)
	pattern = norm(pattern)
	if pattern == host then
		return true
	end
	-- "*.a.b" covers exactly one left-most label; "*.com" never matches
	local suffix = pattern:match("^%*(%.[^%.]+%..+)$")
	if not suffix or #host <= #suffix or host:sub(-#suffix) ~= suffix then
		return false
	end
	return not host:sub(1, #host - #suffix):find(".", 1, true)
end

--- conn = a handshaken LuaSec connection. Returns true, or nil + error.
return function(conn, host)
	local cert = conn:getpeercertificate()
	if not cert then
		return nil, "no peer certificate"
	end
	host = norm(host):gsub("^%[(.*)%]$", "%1")
	local isIp = host:match("^%d+%.%d+%.%d+%.%d+$") or host:find(":", 1, true)
	local san = cert:extensions()[SAN]
	for _, name in ipairs(san and san[isIp and "iPAddress" or "dNSName"] or {}) do
		if isIp and norm(name) == host or not isIp and dnsMatch(name, host) then
			return true
		end
	end
	return nil, "certificate does not match host " .. host
end
