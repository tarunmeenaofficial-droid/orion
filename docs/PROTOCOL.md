# Orion Agent Protocol — version 1

Transport: TLS 1.2/1.3 over TCP 47900 (mbedTLS server, Network.framework client).
Server is authenticated by **certificate pinning** (SHA-256 of the DER cert, from the QR code).
Client is authenticated by its **client certificate** fingerprint (must be in the trust store,
except during an open pairing window).

## Framing
```
uint32 BE  frameLength          (bytes after this field; max 16 MiB + 64 KiB)
uint16 BE  headerLength         (max 64 KiB)
byte[]     header               UTF-8 JSON object
byte[]     body                 optional binary payload (frameLength - 2 - headerLength)
```

### Header envelope
```json
{ "v": 1, "t": "power.action", "id": 42, "re": 0, "sid": "a1b2…", "ts": 1732870000123, … }
```
| field | meaning |
|---|---|
| `v` | protocol version (1). Server rejects unknown major versions with `error{code:"version"}` |
| `t` | message type |
| `id` | client command ID (monotonic per connection). Server caches the last 256 results for idempotent replay |
| `re` | on responses: the `id` being answered |
| `sid` | per-connection epoch issued in `hello.ok`; state-changing commands must carry the epoch of the connection they are sent on, otherwise `stale` (a command replayed after a reconnect is never executed twice) |
| `ts` | sender monotonic ms (diagnostics only, never used for security) |

Responses: `{"t":"ok","re":id,…}` or `{"t":"error","re":id,"code":"…","message":"…"}`.
Error codes: `version, auth, permission, invalid, unsupported, busy, not_found, io, no_space,
checksum, stale, rate_limited, internal`.

## Session
| C→S | S→C | notes |
|---|---|---|
| `hello{role:"control"\|"files", app, appVersion, deviceId}` | `hello.ok{hostId, hostName, sid, agentVersion, caps[], perms[], sunshine{running, httpsPort, version}}` | first message; 5 s deadline |
| `ping{}` | `pong{}` | every 5 s; server watchdog 20 s → session considered lost |

Server events (`re` absent): `event.display` (topology changed), `event.privacy`,
`event.audio`, `event.transfer`, `event.power` (`{action, state:"acknowledged"}`).

## Pairing (only valid while the tray pairing window is open)
`pair.request{nonce, deviceName, deviceId}` → `pair.pending{sas}` → (user clicks Allow on PC)
→ `pair.ok{hostId, hostName, fingerprint, sunshinePin}` or `error{code:"auth"}`. Nonce single use, 120 s TTL,
5 wrong codes close the window. The QR carries `n` (name), `id`, `a` (addresses), `p` (port), `fp` (agent cert
SHA-256) and `k` (nonce) - never the Sunshine PIN, which is only sent after the PC user clicks Allow.
`sunshine.pair{pin}` (trusted devices only) re-pairs the stream if Sunshine forgot the device (self-healing).
`pair.revoke{}` removes the caller from the trust store and unpairs it from Sunshine.

## Power  (permission `power`)
`power.action{action: "lock"|"sleep"|"restart"|"shutdown"}` → `ok{acknowledged:true}`.
Restart/shutdown never force-close apps (no `EWX_FORCE`); Windows may show its own
"apps are blocking" screen. Acknowledgement ≠ completed state; the phone then observes the
host going offline.

## Display  (permission `display`)
* `display.get{}` → `display.state{mode:"internal"|"clone"|"extend"|"external"|"unknown", displays:[{id, name, internal, active, primary, x, y, width, height, refreshHz, modes:[{w,h,hz}]}]}`
* `display.set{primaryId}` makes a display primary (Sunshine streams the primary display); `display.set{restore:true}` returns to the layout before Orion's first change (`display.state.canRestore`).
* `display.set{mode}` → `ok{pending:true, rollbackInMs:15000}`; then client must send
  `display.confirm{}` within 15 s or the agent rolls back automatically.
* `display.mode{displayId, width, height, refreshHz}` → same two-phase commit.
* Unsupported combinations (e.g. `external` with no external display) → `error{unsupported}`.

## Privacy  (permission `display`)
`privacy.get{}` → `privacy.state{supported, reason, active}`;
`privacy.set{active, method:"auto"|"off"|"black"}` → `privacy.state{active, method, methods:{off,black}, note?}`. "off" switches the laptop panel off (virtual display carries the desktop); "black" covers the panel with a capture-excluded black window (WDA_EXCLUDEFROMCAPTURE) at brightness 0. Restored automatically on session loss/agent exit/hotkey.

## Audio
`audio.get{}` → `audio.state{device, volume (0-1), muted}`;
`audio.set{volume?, muted?}` → `audio.state`. Routing (iPhone / laptop / both) is negotiated with
Sunshine at stream launch (`localAudioPlayMode`) plus local mute on the phone.

`file.reveal{dir, path}` opens Explorer on the PC at that folder, with the file selected.

## Segmented uploads (permission `files`, agent-wide, cap `segments`)
For big files the iPhone splits the file into fixed blocks (4 MiB) and sends them over several connections at once
(USB cable + Wi-Fi), in any order:
`file.seg.open{tid,name,size,block,dest,created?,modified?}` → `file.seg.ready{missing:[[first,last],...]}` (also used to
resume: it returns only what is still missing). `file.seg.chunk{tid,offset}` + exactly one block (no reply), on any of the
device's files connections. `file.seg.end{tid,sha256}` → `file.done{...,verifiedOnDisk:true}` after the whole file was read
back from disk and matched, or `file.seg.incomplete{missing}` (resend those), or error `checksum` (discarded).
`file.seg.cancel{tid}`. The file is pre-sized on disk; nothing is moved into place before it verifies.

## Batch helpers (caps `space`, `have`)
- `file.space{dest}` → `{free, total}` bytes of the destination drive (checked before a batch starts).
- `file.have{dest, files:[{name,size}]}` (≤ 5000) → `{have:[bool], names:[string]}`: a file counts as present when
  `name`, or `stem (1..20).ext`, exists in the folder with exactly that size. The iPhone skips those.

## Deferred verification (cap `verify`)
`file.end` / `file.seg.end` with `deferVerify:true` skip the per-file read-back from disk (`verifiedOnDisk:false`); the
network SHA-256 of a normal upload is still checked immediately. After the batch the iPhone calls
`file.verify{dest,name,sha256,size}` for each file → `{verified, reason: ""|missing|size|unreadable|checksum}`
(name must be a plain file name inside the destination folder).

## USB cable link
With the iPhone plugged in, the agent asks Apple Mobile Device Service (usbmux, 127.0.0.1:27015 on Windows) for USB devices
and opens TCP tunnels to port 47901 on the iPhone (`Connect` with PortNumber in network byte order), keeping two spares.
The app pipes local connections to 127.0.0.1:47902 into a spare tunnel; the normal pinned TLS session (agent = TLS server)
runs end to end through it. `net.status.usb = {attached, ready, serial, speedMbps, service}`. Transfers prefer the cable.

## Clipboard (permission `input`; text only, UTF-8, ≤ 1 MiB)
`clipboard.set{}` + body = UTF-8 text → `ok` (invalid UTF-8 → `invalid`, > 1 MiB → `too_large`).
`clipboard.get{}` → `ok{bytes}` + body = the PC clipboard's text (CF_UNICODETEXT). Text travels in the body because
headers are limited to 64 KiB. Advertised as `clipboard` in `hello.ok.caps`.

## Network status (any trusted device)
`net.status` → `{wifi:{connected,ssid,band,channel,signal,rxMbps,txMbps,phy}, hotspot:{on,band,clients,source,offlineReady},
networks:[{name,category}], publicNetwork}`. Cached 3 s on the PC. Used by the stats overlay (Wi-Fi band) and to log a
Public-network warning.

## Files  (permission `files`; use a dedicated connection)
Upload (iPhone → PC):
1. `file.offer{tid, name, size, sha256?, created?, modified?, dest:"iphone-videos"|"iphone-images"|"iphone-files"|"downloads"|"pictures"|"videos"|"documents"|"desktop"}` (iphone-* = sub-folders of Downloads, created on demand; created/modified in ms since 1970)
   → `file.accept{tid, offset}` (offset > 0 when resuming an existing `.orionpart` with same tid/size/hash)
   or `error{no_space|invalid|permission}`.
2. `file.chunk{tid, offset}` + body (≤ 1 MiB) → no response (flow control by TCP); server
   validates `offset == expected`.
3. `file.end{tid, sha256?}` → `file.done{tid, path, name, folder, sha256, size, verifiedOnDisk:true}`: the checksum may come with the offer or here (single-pass streaming). Done only after the received bytes hash to it **and** the saved file, re-read from disk, does too; original dates applied.
   else `error{checksum}` (temp file deleted).
4. `file.cancel{tid}` deletes partial data; `file.pause` = client stops sending; resume = new `file.offer`.

Download (PC → iPhone):
* `file.list{dir:"downloads"|..., path?}` → `file.listing{entries:[{name, size, dir, mtime}]}`
* `file.get{dest, path, offset}` → server streams `file.data{tid, offset}`+body … then
  `file.eof{tid, size, sha256}`. Client verifies before moving the file into place.

Paths are always relative to a whitelisted root; `..`, absolute paths, drive letters, ADS (`:`),
reserved names (`CON`, `NUL`…), control chars and reparse points are rejected.

## Limits
Header ≤ 64 KiB, JSON depth ≤ 16, body ≤ 16 MiB, ≤ 200 control messages/s per connection,
max 4 concurrent connections per trusted device, idle connection timeout 60 s.
