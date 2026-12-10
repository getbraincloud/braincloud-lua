--- Offline direct connect tests (no server): luajit tests/direct/run.lua [filter]
--- Ports of the C# TestDirectCrypto / TestStunClient / TestDirectConnector / TestDirectMesh / TestRelayRoomReady.

package.path = "./?.lua;./?/init.lua;" .. package.path
-- The optional cipher, as a game that copied it in would have it
package.preload["braincloud.direct.chacha20poly1305"] = function()
	return dofile("extras/direct-encryption/chacha20poly1305.lua")
end

local filter = arg[1]
local T = { tests = {} }

function T.test(name, fn)
	T.tests[#T.tests + 1] = { name = name, fn = fn }
end

function T.hex(s)
	return (s:gsub(".", function(c)
		return string.format("%02x", c:byte())
	end))
end

function T.unhex(h)
	return (h:gsub("%x%x", function(x)
		return string.char(tonumber(x, 16))
	end))
end

function T.seq(from, count)
	local t = {}
	for i = 0, count - 1 do
		t[#t + 1] = string.char((from + i) % 256)
	end
	return table.concat(t)
end

function T.eq(actual, expected, msg)
	if actual ~= expected then
		error((msg and msg .. ": " or "") .. "expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
	end
end

function T.ok(v, msg)
	if not v then
		error(msg or "expected true", 2)
	end
end

function T.throws(fn, msg)
	if pcall(fn) then
		error((msg or "expected an error") .. ", got none", 2)
	end
end

for _, file in ipairs({ "test_crypto", "test_stun", "test_room_ready", "test_mesh" }) do
	local ok, err = pcall(function()
		require("tests.direct." .. file)(T)
	end)
	if not ok and tostring(err):find("module 'tests.direct." .. file .. "' not found", 1, true) then
		ok = true
	end
	if not ok then
		print("[  FAILED  ] loading " .. file .. ": " .. tostring(err))
		os.exit(1)
	end
end

local passed, failed = 0, {}
for _, t in ipairs(T.tests) do
	if not filter or t.name:lower():find(filter:lower(), 1, true) then
		local ok, err = xpcall(t.fn, debug.traceback)
		if ok then
			passed = passed + 1
			print("[       OK ] " .. t.name)
		else
			failed[#failed + 1] = t.name
			print("[  FAILED  ] " .. t.name .. "\n    " .. tostring(err))
		end
	end
end
print(string.format("\n%d passed, %d failed", passed, #failed))
os.exit(#failed == 0 and 0 or 1)
