# brainCloud Lua SDK

The [brainCloud](https://getbraincloud.com) client for Lua games: authentication, cloud data,
leaderboards, lobbies, chat, real-time events (RTT) and relay multiplayer.

- **LÖVE 11.4+ and LÖVE 12** (LuaJIT). Desktop: macOS, Windows, Linux.
- Plain **LuaJIT / Lua 5.1** with LuaSocket + LuaSec (servers, tools, other engines).
- Nothing blocks: requests run in the background and callbacks fire from `update()`.

## Install

1. Download `braincloud-lua-<version>.zip` from the [Releases](https://github.com/getbraincloud/braincloud-lua/releases) page.
2. Copy the `braincloud/` folder into your game, next to `main.lua`.

That's it: the folder includes the native networking pack for each desktop platform
(`braincloud/native/`), which LÖVE 11 needs for HTTPS and every LÖVE version needs for
real-time features.

## Connect your app

Run the setup tool from your game folder. It signs you in to brainCloud in the browser, lets
you pick or create an app, and writes `braincloud_config.lua`:

```sh
love path/to/braincloud-lua/tools/braincloud-setup.love .
```

`braincloud_config.lua` is added to your `.gitignore`. Rerun the tool to switch apps, or
`luajit tools/setup/cli.lua --refresh` in CI (with `BRAINCLOUD_APP_ID`,
`BRAINCLOUD_BUILDER_EMAIL`, `BRAINCLOUD_BUILDER_API_KEY`, `BRAINCLOUD_TEAM_ID`).

## Use it

```lua
local BrainCloud = require("braincloud")
local bc = BrainCloud.new()

function love.load()
	bc:init() -- reads braincloud_config.lua
	bc:authenticateAnonymous(function(ok, response)
		if ok then
			print("profile", response.data.profileId)
			bc.leaderboard:postScoreToLeaderboard("highscores", 1200, {}, function(ok2, r)
				print("posted", ok2)
			end)
		else
			print("login failed", response.status_message)
		end
	end)
end

function love.update()
	bc:update() -- required: pumps networking and fires callbacks
end
```

Every call ends with a callback `function(success, response)`; `response` is the server's
`{ status, data }` (or `{ status, reason_code, status_message }` on failure). Calls made in
the same frame are bundled into one request.

Without the setup tool you can initialize directly:
`bc:initialize(appId, appSecret, appVersion, serverUrl)`.

### Saved logins

The wrapper remembers the profile and anonymous ids (in LÖVE's save directory), so
`authenticateAnonymous` returns the same player next launch. `bc:logout(true)` forgets them.
`smartSwitchAuthenticate*` moves an anonymous player to a real login.

### Real-time (RTT)

```lua
bc.rttService:enableRTT(function()
	bc.rttService:registerRTTChatCallback(function(msg) print(msg.operation, msg.data) end)
end, function(err) print("RTT lost", err) end)
```

Lobby, chat, presence, messaging and event callbacks: `registerRTTLobbyCallback`,
`registerRTTChatCallback`, `registerRTTPresenceCallback`, and so on.

### Relay multiplayer

Join a lobby, wait for `ROOM_READY` on the lobby callback, then connect from it:

```lua
bc.relay:registerRelayCallback(function(netId, data) end)
-- room is ROOM_READY's data; picks the port (or secureUrl, or a direct connection) for you
bc.relay:connectFromRoomReady(bc.relay.ConnectionType.UDP, false, room, onConnected, onFailed)
bc.relay:sendToAll("hello", true, false, bc.relay.CHANNEL_HIGH_PRIORITY_1)
```

WebSocket (`ws`, with `ssl = true` for wss), TCP and UDP are supported, with reliable and
ordered channels. `connect(type, { host, port, passcode, lobbyId }, ...)` still works when you
pick the address yourself; `tryGetConnectOptionsFromRoomReady` shows what `connectFromRoomReady`
would use. See the CursorParty example in
[lua-examples](https://github.com/getbraincloud/lua-examples) for a full lobby → relay game.

### Direct connect

With lobby **direct connect**, the players in a small relay lobby connect to each other peer to
peer instead of through a relay server. Opt in once after initializing:

```lua
bc.relay:enableDirectConnect(true)
```

While it's on, each RTT connection runs a quick network test and tells brainCloud whether this
player can connect directly (never its address). A lobby whose type allows direct connect, and
whose members can all connect directly, then sends a `ROOM_READY` with `connectData.type =
"direct"`, and `connectFromRoomReady` connects peer to peer (`isDirect()` is true,
`getConnectionType()` is `"direct"`). If any step fails, the lobby falls back to its relay
server and `connectFromRoomReady` connects there; there's nothing extra to handle. (The lobby
callback still sees `DIRECT_CONNECT` and `DIRECT_CONNECT_FAILED`, without their keys or
addresses, if you want to show progress.) Your relay code doesn't change: `send`,
`sendToPlayers`, `sendToAll`, channels, reliable/ordered, and the `CONNECT`, `DISCONNECT`,
`MIGRATE_OWNER` and `END_MATCH` system messages all work as with a relay server.

- **Platforms:** LÖVE desktop and plain LuaJIT (LuaSocket UDP). iOS and Android are not tested
  yet. The web build has no UDP, so direct connect stays off there.
- **Local addresses:** `setDirectConnectLocalAddresses(true)` lets two players behind the same
  router connect. On by default, except on iOS, where it may trigger the local network
  permission prompt (`NSLocalNetworkUsageDescription`).
- **Resuming:** `resumeDirect()` retries peers that went quiet, using the match's keys. A player
  who left mid-match can `connectFromRoomReady` with the same `ROOM_READY` again within 60
  seconds, unless the match has ended.
- **Progress:** `enableDirectStatus(true)` sends `DIRECT_STATUS` to the relay system callback:
  the stage (`Gathering`, `Punching`, `Reached`, `Failed`, `Connected`) and each peer's state,
  round trip and silence. It never includes addresses. Register the system callback before
  `ROOM_READY` to see the attempt.

Direct connect shares IP addresses with the other members of the lobby, so you may want to tie
it to a player setting.

#### Encryption and export compliance

Direct traffic is always protected, in one of two ways:

| Mode | What it protects against | Included in the SDK |
| --- | --- | --- |
| **Authenticated** (`hmac-sha256`) | No one can forge, change or replay a player's packets, but anyone on the network path can read them, as they can with relay traffic sent over plain UDP | Always |
| **Encrypted** (`chacha20-poly1305`) | The same, and the packets cannot be read | Only if you add it (below) |

brainCloud uses encryption when every member of the lobby can, and authentication otherwise. A
lobby type can require encryption (**Design > Multiplayer > Lobbies**, the lobby type's **Direct
Connect** tab, **Require encryption**); a lobby of that type whose members can't all encrypt uses
its relay server instead.

**Turning encryption on.** Direct connect ships with no encryption code of its own (the native
pack's OpenSSL is for TLS, not used for direct traffic). To add it, copy `extras/direct-encryption/chacha20poly1305.lua` into your game's
`braincloud/direct/` folder. LÖVE has no system ChaCha20-Poly1305 to call, so this is a Lua
implementation (RFC 8439). Until you add it, the SDK logs once that direct traffic is
authenticated only.

**App store export compliance.** App stores ask whether your app uses encryption:

- **Without the file**, direct connect uses cryptography only to authenticate packets and to
  derive the keys for that (HMAC-SHA256 and HKDF-SHA256). Under US and EU export rules,
  cryptography limited to authentication and data integrity is generally not treated as
  encryption, and Apple's questionnaire lists encryption "limited to authentication" among its
  exemptions.
- **With the file**, your game contains a standard encryption algorithm (ChaCha20-Poly1305)
  implemented in the game rather than taken from the operating system. Check what the stores you
  publish in ask about that.

The rest of your game matters too (TLS for brainCloud's HTTPS and WebSockets, other plugins and
SDKs). **This is not legal advice**: check Apple's
[Complying with Encryption Export Regulations](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)
and the requirements of the other stores you publish in.

## Platform notes

| | REST | RTT / secure WebSocket | Relay TCP / UDP / ws |
|---|---|---|---|
| LÖVE 12 | built in (`love.https`) | native pack | built in (LuaSocket) |
| LÖVE 11.4 / 11.5 | native pack | native pack | built in (LuaSocket) |
| Web (love.js) | browser `fetch` via the web bridge | browser WebSocket via the web bridge | `wss` only |
| iOS (LÖVE 11.5) | LuaSec, linked in from `platforms/ios` | LuaSec, linked in from `platforms/ios` | built in (LuaSocket) |
| Android (LÖVE 11.5) | native pack | native pack | built in (LuaSocket) |
| Plain LuaJIT | LuaSec | LuaSec | LuaSocket |

- The native pack ships for macOS (universal), Windows x64, Linux x64 and Android arm64. iOS
  uses its own LÖVE build (see [iOS](#ios) below).
- **Web builds** need one extra file on the page; see [Web](#web-lovejs) below.
- Inside a packaged `.love` or fused executable, LÖVE can't load native libraries directly,
  so the SDK copies them to the save directory on first run.
- TLS always verifies the certificate chain and hostname, using `braincloud/native/cacert.pem`.
  Without it (e.g. a LuaRocks install) the SDK uses `SSL_CERT_FILE` or the system CA bundle,
  and refuses to connect if it finds neither.

## Web (love.js)

[love.js](https://github.com/Davidobot/love.js) runs a LÖVE 11 game in the browser. Browsers don't
let Lua open network connections, so the SDK hands its requests to a small JavaScript file on the
page, `braincloud-web.js` (the "web bridge"). Your game code doesn't change: the SDK detects
`love.system.getOS() == "Web"` and switches over by itself.

You need Node.js 18+.

**1. Make a `.love` without the native pack** (browsers can't load it). From your game folder:

```sh
zip -9 -r ../MyGame.love . -x 'braincloud/native/*'
```

**2. Convert it** (`-c` = compatibility mode, works on any web host; `-m` = memory, raise it for big games):

```sh
npx -y love.js@11.4.1 -c -m 134217728 -t "My Game" ../MyGame.love ../MyGame-web
```

**3. Copy the web bridge next to `index.html`:**

```sh
cp braincloud/web/braincloud-web.js ../MyGame-web/
```

**4. Edit `MyGame-web/index.html` in two places.** Load the bridge just before `game.js`:

```html
<script type="text/javascript" src="braincloud-web.js"></script>
<script type="text/javascript" src="game.js"></script>
```

Then find `Love(Module);` (inside `applicationLoad`) and attach the bridge just before it:

```js
var applicationLoad = function () {
  braincloudWeb.attach(Module);
  Love(Module);
};
```

love.js writes a fresh `index.html` every time it runs, so redo step 4 after each conversion.

**5. Test it from a local web server** (opening `index.html` straight from disk doesn't work):

```sh
cd ../MyGame-web && npx -y http-server -p 8080 -c-1
```

Open http://localhost:8080 and click the page once (browsers mute audio until you do). To publish,
upload the whole folder to any static host (S3, itch.io as an HTML game, GitHub Pages, ...).

**If it doesn't work**, open the browser console (Chrome: Cmd+Option+J / Ctrl+Shift+J):

- `bc:init()` succeeds but login never calls back, and the console shows lines starting with
  `@@BCWEB@@`: the bridge isn't attached. Check steps 3 and 4.
- Out-of-memory error: raise `-m` in step 2 (e.g. `268435456`).
- Make sure `bc:update()` runs every frame; on web that's how replies come back.

Web limits: love.js is LÖVE 11 running plain Lua 5.1 (no LuaJIT `ffi`, no `love.thread`, no native
modules), saves live in the browser's storage.

## iOS

iOS apps can't load the native pack, so LuaSec + OpenSSL are linked into LÖVE itself. Add two things
to your LÖVE 11.5 iOS build:

- `platforms/ios/lib/<iphoneos|iphonesimulator>/libbcssl.a`: link it into the `love-ios` target.
- `platforms/ios/love-11.5-ios.patch`: apply it to the LÖVE source (`patch -p1`). It preloads
  `ssl.core`, `ssl.context`, `ssl.x509` and `ssl.config` from that library.

The [CursorParty example](https://github.com/getbraincloud/lua-examples) has a build script that
does this end to end (download, patch, sign, install): `platforms/ios/build.sh`.

## Android

The native pack includes `android-arm64`, so the SDK works in any LÖVE 11.5 Android build of your
game with nothing extra. Ship `braincloud/native/android-arm64/ssl.so` inside your game, as on
desktop. The [CursorParty example](https://github.com/getbraincloud/lua-examples) repackages the
official LÖVE APK in `platforms/android/build.sh`. Set `t.window.resizable = false` in `conf.lua`
on phones, or the game follows the device's rotation.

## Tests

```sh
BC_TEST_IDS=path/to/test_ids.txt luajit tests/run.lua [Leaderboard,Relay] [-t testName]
tests/love/run.sh path/to/test_ids.txt   # the same flows inside LÖVE
luajit tests/direct/run.lua [filter]     # direct connect, offline: C# test vectors, STUN, loopback mesh
```

## License

Apache 2.0 — see [LICENSE](LICENSE). Bundled third-party code is listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
