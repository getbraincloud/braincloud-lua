local ROOT = (...):match("^(.*)%.[^%.]+%.[^%.]+$")
local json = require(ROOT .. ".lib.json")

local Relay = {}
Relay.__index = Relay

Relay.ConnectionType = {
	INVALID = "invalid",
	WEBSOCKET = "ws",
	TCP = "tcp",
	UDP = "udp",
	-- Peer to peer, without a relay server, once the lobby's direct connect attempt succeeds
	DIRECT = "direct",
}

local RS_CLIENT_ERROR = 90300
local ROOM_READY_ERROR_PREFIX = "Relay: cannot connect from ROOM_READY: "
local ROOM_READY_NOT_AN_OBJECT = "no ROOM_READY event was given, or it is not a JSON object"
local ROOM_READY_WRONG_EVENT = "expected a ROOM_READY event, not "
local ROOM_READY_NO_CONNECT_DATA = "the event has no connectData"
local ROOM_READY_NO_ADDRESS = "connectData has no address or ports"
local ROOM_READY_NO_SECURE_WEBSOCKET = "a secure WebSocket was asked for, but this server offers none (secure relay connections are not enabled for this app, or not available from this host)"
local ROOM_READY_BAD_TYPE = "the preferred connection type must be WEBSOCKET, TCP or UDP, not "
local ROOM_READY_NO_PASSCODE = "the event has no passcode"
local ROOM_READY_NO_LOBBY_ID = "the event has no lobbyId"

Relay.TO_ALL_PLAYERS = 0xFFFFFFFFFF
Relay.CHANNEL_HIGH_PRIORITY_1 = 0
Relay.CHANNEL_HIGH_PRIORITY_2 = 1
Relay.CHANNEL_NORMAL_PRIORITY = 2
Relay.CHANNEL_LOW_PRIORITY = 3

function Relay.new(brainCloudClient)
	local self = setmetatable({}, Relay)
	self.client = brainCloudClient
	return self
end

function Relay:_comms()
	return self.client.brainCloudRelayComms
end

--- Start a connection, based on connection type to
-- brainClouds Relay Servers. Connect options come in
-- from ROOM_ASSIGNED lobby callback.
-- @param connectionType
-- @param host
-- @param port
-- @param passcode
-- @param lobbyId
-- 
-- @param callback Callback objects that report Success or Failure|Disconnect.
--        @note SSL option will only work with WEBSOCKET connetion type.
-- 
-- With ConnectionType.DIRECT (ROOM_READY connectData type "direct") only options.lobbyId is used:
-- players connect over the sockets the direct connect attempt established.
function Relay:connect(connectionType, options, success, failure)
	if type(connectionType) == "table" then
		connectionType, options, success, failure = Relay.ConnectionType.WEBSOCKET, connectionType, options, success
	end
	self:_comms():connect(connectionType, options, success, failure)
end

--- True while connecting or connected peer to peer, without a relay server.
function Relay:isDirect()
	return self:_comms():isDirect()
end

--- WEBSOCKET, TCP or UDP via a relay server, DIRECT peer to peer, or INVALID when not connecting or connected.
function Relay:getConnectionType()
	return self:_comms():getConnectionType()
end

local function nonEmpty(v)
	return type(v) == "string" and v ~= "" and v or nil
end

local function port(ports, key)
	local v = ports[key]
	v = tonumber(v)
	if v and v == math.floor(v) and v > 0 and v <= 65535 then
		return v
	end
	return nil
end

--- How to connect from a ROOM_READY event (whole, or its data). Returns connectionType, options or nil, nil, error.
function Relay.resolveRoomReady(preferredType, useSsl, roomReady)
	if type(roomReady) == "string" then
		local ok, decoded = pcall(json.decode, roomReady)
		roomReady = ok and decoded or nil
	end
	if type(roomReady) ~= "table" then
		return nil, nil, ROOM_READY_NOT_AN_OBJECT
	end
	local operation = roomReady.operation
	if type(operation) == "string" and operation ~= "ROOM_READY" then
		return nil, nil, ROOM_READY_WRONG_EVENT .. operation
	end
	local data = type(roomReady.data) == "table" and roomReady.data or roomReady
	local cd = data.connectData
	if type(cd) ~= "table" then
		return nil, nil, ROOM_READY_NO_CONNECT_DATA
	end
	local options = {}
	if cd.type == "direct" then
		-- Peer to peer: no server, address or passcode, only the lobby id
		options.lobbyId = nonEmpty(data.lobbyId)
		if not options.lobbyId then
			return nil, nil, ROOM_READY_NO_LOBBY_ID
		end
		return Relay.ConnectionType.DIRECT, options
	end

	local connectionType = preferredType
	local address, ports = nonEmpty(cd.address), type(cd.ports) == "table" and cd.ports or nil
	if not address or not ports then
		-- WSS only needs secureUrl; the server may omit address/ports
		if not (useSsl and preferredType == Relay.ConnectionType.WEBSOCKET and nonEmpty(cd.secureUrl)) then
			return nil, nil, ROOM_READY_NO_ADDRESS
		end
		ports = {}
	end
	local p = port(ports, "gamelift") or port(ports, "i3d")
	if p then
		-- These hosts offer the relay on one port, over WebSocket without SSL
		if useSsl then
			return nil, nil, ROOM_READY_NO_SECURE_WEBSOCKET
		end
		connectionType = Relay.ConnectionType.WEBSOCKET
		options.host, options.port = address, p
	elseif useSsl and preferredType == Relay.ConnectionType.WEBSOCKET then
		-- A complete wss:// URL, used as given; only brainCloud relays send one
		local url = nonEmpty(cd.secureUrl)
		if not url then
			return nil, nil, ROOM_READY_NO_SECURE_WEBSOCKET
		end
		options.host, options.port, options.ssl = url, 0, true
	else
		local key = ({ ws = "ws", tcp = "tcp", udp = "udp" })[preferredType]
		if not key then
			return nil, nil, ROOM_READY_BAD_TYPE .. tostring(preferredType)
		end
		p = port(ports, key)
		if not p then
			local offered = {}
			for k in pairs(ports) do
				offered[#offered + 1] = k
			end
			table.sort(offered)
			return nil, nil, "the server offers no " .. key .. " port (it offers " .. table.concat(offered, ", ") .. ")"
		end
		options.host, options.port = address, p
	end
	options.passcode = nonEmpty(data.passcode)
	options.lobbyId = nonEmpty(data.lobbyId)
	-- The relay checks both when it accepts the connection
	if not options.passcode then
		return nil, nil, ROOM_READY_NO_PASSCODE
	end
	if not options.lobbyId then
		return nil, nil, ROOM_READY_NO_LOBBY_ID
	end
	return connectionType, options
end

--- Connects using a lobby's ROOM_READY event (the table the lobby callback received, its data, or JSON),
-- for whichever kind of server the lobby launched:
--   Direct (connectData type "direct", see enableDirectConnect): peer to peer as DIRECT; preferredType and
--   useSsl don't apply. brainCloud relay and Edgegap: the port for preferredType, no fallback; with useSsl
--   and WEBSOCKET, the server's secureUrl. GameLift and i3D: their one port, over WebSocket.
-- useSsl applies only to WebSocket and never falls back to insecure. An unusable event goes to
-- failure(message, 403, RS_CLIENT_ERROR) before this returns.
function Relay:connectFromRoomReady(preferredType, useSsl, roomReady, success, failure)
	local connectionType, options, err = Relay.resolveRoomReady(preferredType, useSsl, roomReady)
	if not connectionType then
		self.client:debugLog(ROOM_READY_ERROR_PREFIX .. err)
		if failure then
			failure(ROOM_READY_ERROR_PREFIX .. err, 403, RS_CLIENT_ERROR)
		end
		return
	end
	self:connect(connectionType, options, success, failure)
end

--- What connectFromRoomReady would connect with, without connecting.
--- Returns true, connectionType, options, or false, nil, nil, error.
function Relay:tryGetConnectOptionsFromRoomReady(preferredType, useSsl, roomReady)
	local connectionType, options, err = Relay.resolveRoomReady(preferredType, useSsl, roomReady)
	if not connectionType then
		return false, nil, nil, err
	end
	return true, connectionType, options, nil
end

--- Opts this player in to direct connect: players in a small relay lobby connect peer to peer instead
-- of through a relay server. Off by default; always off on the web (no UDP).
-- Call once after initializing; lasts through RTT reconnects and logins until init. While on, each RTT
-- connect tests the network and reports it; a lobby tries direct connect only if every member can.
-- Direct connect shares IP addresses within the lobby. Turning it off withdraws the report.
function Relay:enableDirectConnect(enable)
	self.client.directProbe:setEnabled(enable)
end

function Relay:isDirectConnectEnabled()
	return self.client.directProbe:isEnabled()
end

--- Whether direct connect offers local-network addresses, so players behind one router can connect.
-- On by default except on iOS, where it may prompt for local network access (NSLocalNetworkUsageDescription).
function Relay:setDirectConnectLocalAddresses(include)
	self.client.directConnector.includeLocalAddresses = include == true
end

function Relay:getDirectConnectLocalAddresses()
	return self.client.directConnector.includeLocalAddresses
end

--- Sends DIRECT_STATUS to the system callback: direct connect progress for a loading screen or HUD.
-- Off by default.
function Relay:enableDirectStatus(enable)
	self:_comms():setDirectStatusEnabled(enable)
end

function Relay:isDirectStatusEnabled()
	return self:_comms():isDirectStatusEnabled()
end

--- Retries peers lost to silence with this match's keys and addresses; no new attempt. Peers that left
-- aren't retried. False outside a running direct match. A player that left mid-match can instead
-- connect DIRECT to the same lobby within 60 seconds, unless the match ended.
function Relay:resumeDirect()
	return self:_comms():resumeDirect()
end

--- Disconnects from the relay server
-- 
-- 
function Relay:disconnect()
	self:_comms():disconnect()
end

--- Requests to end the current match on the relay server
-- 
-- 
function Relay:endMatch(json)
	self:_comms():endMatch(json or {})
end

function Relay:isConnected()
	return self:_comms():isConnected()
end

--- Last round-trip time to the relay server, in ms (999 = unknown/timed out).
function Relay:getPing()
	return self:_comms():getPing()
end

--- Set the ping interval. Ping allows to keep the connection
-- alive, but also inform the player of his current ping.
-- The default is 1 second interval.
-- 
-- 
function Relay:setPingInterval(seconds)
	self:_comms():setPingInterval(seconds)
end

function Relay:getOwnerProfileId()
	return self:_comms():getOwnerProfileId()
end

function Relay:getOwnerCxId()
	return self:_comms():getOwnerCxId()
end

function Relay:getProfileIdForNetId(netId)
	return self:_comms():getProfileIdForNetId(netId)
end

function Relay:getNetIdForProfileId(profileId)
	return self:_comms():getNetIdForProfileId(profileId)
end

function Relay:getCxIdForNetId(netId)
	return self:_comms():getCxIdForNetId(netId)
end

function Relay:getNetIdForCxId(cxId)
	return self:_comms():getNetIdForCxId(cxId)
end

--- Register callback for relay messages coming from peers.
-- 
-- @param callback Called whenever a relay message was received.
-- 
function Relay:registerRelayCallback(callback)
	self:_comms():registerRelayCallback(callback)
end

function Relay:deregisterRelayCallback()
	self:_comms():deregisterRelayCallback()
end

--- Register callback for RelayServer system messages.
-- 
-- @param callback Called whenever a system message was received. function(json)
--        # CONNECT
--        Received when a new member connects to the server.
--        {
--        op: "CONNECT",
--        profileId: "...",
--        ownerId: "...",
--        netId: #
--        }
--        # NET_ID
--        Receive the Net Id assossiated with a profile Id. This is
--        sent for each already connected members once you
--        successfully connected.
--        {
--        op: "NET_ID",
--        profileId: "...",
--        netId: #
--        }
--        # DISCONNECT
--        Received when a member disconnects from the server.
--        {
--        op: "DISCONNECT",
--        profileId: "..."
--        }
--        # MIGRATE_OWNER
--        If the owner left or never connected in a timely manner,
--        the relay-server will migrate the role to the next member
--        with the best ping. If no one else is currently connected
--        yet, it will be transferred to the next member in the
--        lobby members' list. This last scenario can only occur if
--        the owner connected first, then quickly disconnected.
--        Leaving only unconnected lobby members.
--        {
--        op: "MIGRATE_OWNER",
--        profileId: "..."
--        }
--        # DIRECT_STATUS
--        Direct connect progress, only with enableDirectStatus on. Sent on register, on change, and
--        each second while timers move. No addresses.
--        stage: None, Gathering, Punching, Reached (waiting for ROOM_READY), Failed (relay used), Connected.
--        peers[].state: punching, reached; then waiting, connected, quiet (2s+ silent), left, lost.
--        {
--        op: "DIRECT_STATUS", enabled: true, networkTest: "Accepted", natMapping: "eim", udp: true,
--        stage: "Punching", lobbyId: "...", msLeft: #, lastEvent: "...",
--        peers: [ { profileId: "...", cxId: "...", netId: #, state: "reached", rttMs: #, silentMs: # } ]
--        }
-- 
function Relay:registerSystemCallback(callback)
	self:_comms():registerSystemCallback(callback)
end

function Relay:deregisterSystemCallback()
	self:_comms():deregisterSystemCallback()
end

--- Send a packet to peer(s)
-- 
-- @param data Byte array for the data to send
-- @param size Size of data in bytes
-- @param toNetId The net id to send to, TO_ALL_PLAYERS to relay to all.
-- @param reliable Send this reliable or not.
-- @param ordered Receive this ordered or not.
-- @param channel One of: (CHANNEL_HIGH_PRIORITY_1, CHANNEL_HIGH_PRIORITY_2, CHANNEL_NORMAL_PRIORITY, CHANNEL_LOW_PRIORITY)
-- 
function Relay:send(data, toNetId, reliable, ordered, channel)
	self:_comms():sendRelay(data, 2 ^ toNetId, reliable, ordered, channel)
end

--- Send a packet to any players by using a mask
-- 
-- @param data Byte array for the data to send
-- @param size Size of data in bytes
-- @param playerMask Mask of the players to send to. 0001 = netId 0, 0010 = netId 1, etc. If you pass ALL_PLAYER_MASK you will be included and you will get an echo for your message. Use sendToAll instead, you will be filtered out. You can manually filter out by : ALL_PLAYER_MASK &= ~(1 << myNetId)
-- @param reliable Send this reliable or not.
-- @param ordered Receive this ordered or not.
-- @param channel One of: (CHANNEL_HIGH_PRIORITY_1, CHANNEL_HIGH_PRIORITY_2, CHANNEL_NORMAL_PRIORITY, CHANNEL_LOW_PRIORITY)
-- 
function Relay:sendToPlayers(data, playerMask, reliable, ordered, channel)
	self:_comms():sendRelay(data, playerMask, reliable, ordered, channel)
end

--- Send a packet to all except yourself
-- 
-- @param data Byte array for the data to send
-- @param size Size of data in bytes
-- @param reliable Send this reliable or not.
-- @param ordered Receive this ordered or not.
-- @param channel One of: (CHANNEL_HIGH_PRIORITY_1, CHANNEL_HIGH_PRIORITY_2, CHANNEL_NORMAL_PRIORITY, CHANNEL_LOW_PRIORITY)
-- 
function Relay:sendToAll(data, reliable, ordered, channel)
	local comms = self:_comms()
	local mask = Relay.TO_ALL_PLAYERS
	local myNetId = comms:getNetId()
	if myNetId and myNetId >= 0 and myNetId < 40 then
		mask = mask - 2 ^ myNetId
	end
	comms:sendRelay(data, mask, reliable, ordered, channel)
end

return Relay
