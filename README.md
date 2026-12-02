# 🚀 OmniCast Client Flutter SDK

[![pub package](https://img.shields.io/badge/pub-v0.1.0-blue.svg)](https://pub.dev/packages/omnicast_client)
[![Flutter](https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter)](https://flutter.dev)
[![WebRTC](https://img.shields.io/badge/WebRTC-SFU-FF3E00?logo=webrtc)](https://webrtc.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

An enterprise-grade, high-performance Flutter client SDK designed for building ultra-low-latency interactive live broadcasting, real-time video/audio streaming, multi-guest co-hosting, host-vs-host PK battles, and real-time social interactions (live chat, virtual gifts, dynamic participant metadata, and viewer tracking). Powered by the **OmniCast Real-Time WebRTC SFU Engine**.

---

## 📑 Table of Contents

1. [🌟 High-Level Overview](#-high-level-overview)
2. [🏗️ Architectural Design (Headless & Modular)](#️-architectural-design-headless--modular)
3. [📦 Installation & Permissions](#-installation--permissions)
4. [🔑 Initialization & Auth](#-initialization--auth)
5. [🎥 Quick Start (Viewer & Host)](#-quick-start-viewer--host)
6. [🖼️ Headless Video Rendering (`OmniCastVideoView`)](#️-headless-video-rendering-omnicastvideoview)
7. [👥 Real-Time Viewer Tracking & Avatar Bar](#-real-time-viewer-tracking--avatar-bar)
8. [🏷️ Custom Dynamic Metadata (VIP Badges, Levels, Frames)](#️-custom-dynamic-metadata-vip-badges-levels-frames)
9. [🎛️ Media Quality, Simulcast & Dynacast](#️-media-quality-simulcast--dynacast)
10. [🔋 Battery & Hardware Lifecycle Optimization](#-battery--hardware-lifecycle-optimization)
11. [🎤 Multi-Guest Stage & Co-Hosting](#-multi-guest-stage--co-hosting)
12. [🎁 Chat, Gifts & Animated Overlay](#-chat-gifts--animated-overlay)
13. [⚔️ Host vs Host PK Battle System](#️-host-vs-host-pk-battle-system)
14. [📱 Full Complete Working Screen Example](#-full-complete-working-screen-example)

---

## 🌟 High-Level Overview

OmniCast Flutter SDK is built with two core philosophies:
- **100% Headless UI Freedom**: The SDK provides state and controllers. You have 100% freedom over your design—no forced layouts, no rigid widgets.
- **Extreme Hardware Performance**: Lazy WebRTC renderer allocation, aggressive memory cleanup, background battery saving, and isolate-based JSON parsing for 10,000+ participant rooms.

```mermaid
graph TD
    subgraph UI ["📱 Application Layer (Your Custom Flutter UI)"]
        CustomUI["🎨 Custom Live Stream Widgets / Screens"]
        VideoView["🖼️ OmniCastVideoView (Headless Lazy Renderer)"]
        AvatarBar["👥 Horizontal Live Viewer Avatars"]
        PKBattleStage["⚔️ OmniCastPKBattleView & Score Bar"]
        GiftOverlay["🎁 GiftOverlayManager (Animated Banners)"]
    end

    subgraph StateLayer ["⚡ Granular Reactive State Layer (Atomic Providers)"]
        VN1["👁️ totalViewerCount (ValueNotifier)"]
        VN2["👥 activeViewersList (ValueNotifier)"]
        VN3["⚔️ pkStateNotifier (ValueNotifier)"]
        VN4["🪙 userBalanceNotifier (ValueNotifier)"]
        VN5["🎤 isMicrophoneMutedNotifier (ValueNotifier)"]
    end

    subgraph CoreSDK ["🚀 OmniCast Client SDK (Modular Facade)"]
        Facade["OmniCastClient (Single Global Entrypoint)"]
        
        subgraph SubModules ["📦 Specialized Sub-Modules"]
            Room["🏛️ client.room (RoomManager)<br/>• createRoom / joinRoom (JWT Token)<br/>• Real-Time Viewer Tracking (50ms Throttle)<br/>• Modalities: Video & Audio-Only"]
            Media["🎛️ client.media (MediaController)<br/>• VideoParameters (1080p, 720p, Custom)<br/>• Simulcast Triple Layer ('f','h','q')<br/>• Dynacast Upstream Muting<br/>• Background Battery Auto-Pause"]
            Seats["🎤 client.seats (SeatManager)<br/>• Co-Host Requests & Invitations<br/>• Seamless In-Place SDP Upgrade<br/>• Stage Demotion & Pinning"]
            Interaction["🎁 client.interaction (InteractionManager)<br/>• High-Speed Chat Stream<br/>• Virtual Gifts & Coin Economy<br/>• Balance Sync"]
            PK["⚔️ client.pk (PKManager)<br/>• Cross-Room Host Battles<br/>• Real-Time Score Sync<br/>• Countdown Timer & Punishment Phase"]
        end
    end

    subgraph LowLevel ["🔧 Core Engine Controllers"]
        Signaling["📡 SignalingClient<br/>• JSON Framing & Keep-Alive Heartbeats<br/>• Background Isolate Parsing (>8KB Payload)"]
        WebRTC["🎥 WebRTCManager & MediaStreamManager<br/>• PeerConnection & Transceivers<br/>• Local Camera / Microphone Hardware<br/>• Remote Track Renderers"]
    end

    subgraph BackendEngine ["🌐 OmniCast Backend & SFU Engine"]
        WSServer["🔌 WebSocket Signaling Server (JWT Verified)"]
        SFU["⚡ WebRTC SFU Cluster<br/>• Selective Forwarding Unit (SFU)<br/>• Simulcast Layer Routing<br/>• Cross-Room Media Bridging"]
    end

    %% UI & Facade Connections
    CustomUI -->|"Calls Methods"| Facade
    VideoView -->|"Binds Track"| WebRTC
    GiftOverlay -->|"Listens"| Interaction
    
    Facade --> Room
    Facade --> Media
    Facade --> Seats
    Facade --> Interaction
    Facade --> PK

    %% State Bindings
    Room -->|"Updates"| VN1 & VN2
    PK -->|"Updates"| VN3
    Interaction -->|"Updates"| VN4
    Media -->|"Updates"| VN5

    VN1 & VN2 -->|"ValueListenableBuilder"| AvatarBar
    VN3 -->|"ValueListenableBuilder"| PKBattleStage
    VN4 -->|"ValueListenableBuilder"| CustomUI
    
    %% Engine Bindings
    Room --> Signaling
    Seats --> Signaling
    Interaction --> Signaling
    PK --> Signaling
    Media --> WebRTC

    Signaling <-->|"wss://.../ws?token=JWT"| WSServer
    WebRTC <-->|"WebRTC RTP / SRTP Streams"| SFU
    WSServer <-->|"Control Channel"| SFU
```

---

## 📦 Installation & Permissions

### 1. Add dependency to `pubspec.yaml`
```yaml
dependencies:
  flutter:
    sdk: flutter
  omnicast_client: ^0.3.0
```

```bash
flutter pub get
```

### 2. Configure Native Permissions

#### iOS (`ios/Runner/Info.plist`)
```xml
<key>NSCameraUsageDescription</key>
<string>Camera access is required for broadcasting live video.</string>
<key>NSMicrophoneUsageDescription</key>
<string>Microphone access is required for live audio streaming.</string>
```

#### Android (`android/app/src/main/AndroidManifest.xml`)
```xml
<uses-permission android:name="android.permission.CAMERA" />
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<uses-permission android:name="android.permission.INTERNET" />
<uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />
<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
<uses-permission android:name="android.permission.CHANGE_NETWORK_STATE" />
<!-- Bluetooth headsets (Android 12+ needs BLUETOOTH_CONNECT for audio routing) -->
<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
```

Requirements: Android `minSdk 23` or newer, iOS 13 or newer. Use `https`/`wss` in production; only a debug build should
set `android:usesCleartextTraffic="true"`.

### 3. Keep audio alive in the background (optional, per app)

By default the SDK pauses the publisher camera and remote video when the app goes to the background and keeps
**audio** running. Whether the OS lets audio continue is the app's decision:

* **iOS:** add `UIBackgroundModes` -> `audio` to `Info.plist`.
```xml
<key>UIBackgroundModes</key>
<array><string>audio</string></array>
```
* **Android 11+:** the OS silences the microphone of a background app. To keep a host broadcasting audio with the
  screen off, run a foreground service of type `microphone` (for example with the `flutter_foreground_task`
  package) while a live session is on, and declare it:
```xml
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MICROPHONE" />
```
  A viewer that only listens needs no service for playback on most devices, but also should use one if the app must
  keep playing for long periods with the screen off.
* **Audio route (speaker / earpiece / Bluetooth):** the SDK turns the speakerphone on when the first remote audio
  arrives. Change it later with `Helper.setSpeakerphoneOn(false)` or `Helper.selectAudioOutput(deviceId)` from
  `flutter_webrtc`.

### 4. Check the server version at startup

```dart
final compat = await client.checkServerCompatibility();
if (!compat.canConnect) {
  // The server no longer serves this SDK's protocol: ask the user to update the app.
}
```

---

## 🔑 Initialization & Auth

### Fastest start: three values (like LiveKit's URL + key + secret)

All an app needs is the server address, the API key and the API secret. The SDK fetches its own session tokens and
TURN servers, connects, and renews tokens when they expire:

```dart
final client = await OmniCastClient.init(
  serverUrl: 'live.example.com',   // host url (scheme optional: https/wss by default, ws for localhost and IPs)
  apiKey: 'YOUR_API_KEY',
  apiSecret: 'YOUR_API_SECRET',
  lobbyUserId: 'user-42',          // optional: connect now so rooms can be listed
);

await client.createRoom(roomId: 'room-1', userId: 'user-42');   // host: camera + mic + publish
await client.joinRoom(roomId: 'room-1', userId: 'user-77');     // viewer
```

Where do the values come from? The server prints `API_KEY` / `API_SECRET` on first start, or you read them from its
`.env` / project settings. Verified against a real server in `test/integration/live_keysecret_test.dart`.

> **Security:** with this setup the secret ships inside the app, so anyone who unpacks it can act as your project.
> That is fine for development, internal tools and trusted builds. For an app in public stores, use `tokenProvider`
> (next section) so the secret stays on your backend; it is a one-line change and nothing else in your code moves.

An OmniCast server hosts many **projects** (tenants). Every project has its own API key + secret, its own rooms,
limits and webhook, and cannot see another project's data. The SDK never signs tokens itself any more: a
**session token** is issued by the server for your project, and the server decides what it allows.

### Production: your backend issues the token (recommended)

Keep the API key + secret on **your** backend. The app asks your backend, which calls the OmniCast server:

```dart
final client = await OmniCastClient.init(
  serverUrl: 'live.example.com',
  lobbyUserId: currentUser.id, // optional: connect right away so you can list rooms
  tokenProvider: (req) async {
    // req.userId, req.roomId (null = lobby), req.role ('host' | 'viewer'), req.userName ...
    final res = await http.post(
      Uri.parse('https://api.example.com/live/token'),
      headers: {'Authorization': 'Bearer ${session.accessToken}', 'Content-Type': 'application/json'},
      body: jsonEncode(req.toJson()),
    );
    if (res.statusCode != 200) throw Exception('token request failed: ${res.statusCode}');
    return OmniCastCredentials.fromServerJson(jsonDecode(res.body)); // token + TURN servers
  },
);
```

Your backend (example: Laravel) authenticates **your** user, decides whether they may host/join, and forwards to the
OmniCast server. It must never trust `role` blindly: a normal user must not get `host`.

```php
// POST /live/token  (behind your own auth middleware)
$res = Http::withHeaders(['X-API-KEY' => config('omnicast.key'), 'X-API-SECRET' => config('omnicast.secret')])
    ->post(config('omnicast.url').'/api/auth/token', [
        'api_key'    => config('omnicast.key'),
        'api_secret' => config('omnicast.secret'),
        'user_id'    => (string) $request->user()->id,          // from YOUR session, not from the request body
        'user_name'  => $request->user()->name,
        'room_id'    => $request->input('room_id'),
        'role'       => $request->user()->canHost() ? $request->input('role', 'viewer') : 'viewer',
    ]);
return response()->json($res->json(), $res->status());
```

The response (`token`, `expires_in`, `ice_servers` with short-lived TURN credentials) goes straight back to the app.
The SDK applies the TURN servers automatically (needed for users on mobile networks / strict NATs) and asks the
provider again if the token has expired when it reconnects.

### Development: key + secret in the app

For a quick start you can let the SDK ask the server itself. **Do not ship this**: anyone who unpacks the app can read
the secret and act as your project.

```dart
final client = await OmniCastClient.init(
  serverUrl: 'live.example.com',
  apiKey: 'YOUR_API_KEY',
  apiSecret: 'YOUR_API_SECRET',
  lobbyUserId: 'dev-user',
);
```

### Token rules (enforced by the server)

- A token is bound to **one project**, **one user** and, for `createRoom`/`joinRoom`, **one room**. It cannot be used
  to enter another room.
- Room ids: letters, digits, `.`, `_`, `-`, max 128 characters. User ids: 1-128 characters without spaces or
  `* ? [ ] \`. The SDK checks this locally and throws `OmniCastException(invalidRoomId / invalidUserId)`.
- A viewer cannot publish until the host accepts a seat request; role and permissions are never taken from the app.

### Handling refusals

Server decisions arrive asynchronously on `client.onError`; REST/local failures are thrown as `OmniCastException`.

```dart
client.onError.listen((e) {
  switch (e.code) {
    case OmniCastErrorCode.tenantLimitExceeded: // e.limit: max_concurrent_rooms | max_participants_total
      showSnack('Live is at capacity right now, try again later');
    case OmniCastErrorCode.roomFull:
      showSnack('This room is full');
    case OmniCastErrorCode.userBanned:
      showSnack('You were removed from this room');
    case OmniCastErrorCode.rateLimited: // chat too fast, API rate limit
      break;
    case OmniCastErrorCode.nodeFull: // this server node is at its limit; retry (e.retryAfter), the LB picks another
      showSnack('Busy right now, retrying...');
    case OmniCastErrorCode.giftNotAllowed: // see "Chat, Gifts": credit gifts from your backend
      break;
    case OmniCastErrorCode.unauthorized:   // token rejected / expired
    case OmniCastErrorCode.tenantSuspended: // project suspended by the operator
      signOutOrContactSupport();
    default:
      log('live error: $e');
  }
});
```

When the server refuses a join or publish (`e.isSessionFatal`), the SDK tears down the half-started local session
(camera, peer connection) so your UI is not left "in a room" that does not exist.

### Network changes (WiFi ⇄ mobile data) and server-full

You do not have to write any reconnect code.

- **Seamless resume.** When the WebSocket drops, the SDK reconnects (1s, 2s, 3s, 5s, 8s, 12s, then every 15s, with jitter) and
  presents the server's single-use `resume` token. The server keeps your PeerConnection parked for about 20-25
  seconds, re-attaches it to the new socket, and restarts ICE itself. Video/audio continue and you stay in the
  room: no `join` again, no flicker of "participant left". Listen to `client.onSessionResumed` if you want to show
  a "back online" hint, and to `client.state.connectionState` (a `ChangeNotifier`) for the offline state.
- **Fallback.** If the server could not resume (parked too long, server restarted, room already ended) the SDK
  re-enters the room automatically with the message that fits your role: the host sends `create_room`, a co-host
  `publish`, a viewer `join_room`. An ICE restart on a live session sends `ice_restart` (no offer, no second join);
  the server answers with an offer and the SDK answers that.
- **Dead connections are detected.** A socket that goes silent (Wi-Fi to cellular handoff, a NAT that dropped the
  mapping) used to stay "connected" forever. Every inbound frame counts as proof of life; after twice the heartbeat
  interval of silence (or the server's `ping_timeout_ms`, if longer) the socket is closed and the reconnect/resume
  path above starts. On native platforms WebSocket ping frames are sent too. Call `client.notifyNetworkChanged()`
  from your connectivity listener (for example `connectivity_plus`) to replace the socket at once.
- **Offer collisions (glare).** If the server's offer arrives while ours is waiting for its answer, the SDK rolls its
  offer back, answers the server's at once, and then a host or co-host sends a fresh `publish` offer (no more waiting
  and failing). A viewer sends none: its media is negotiated by the server's offers, and a `join_room` would open a
  second session on the server. ICE candidates are applied in order with the SDP, and candidates of a description
  that has not arrived yet are held.
- **Start failures are errors.** `createRoom` / `joinRoom` throw an `OmniCastException` (and reset the room state)
  when the socket cannot connect, the offer cannot be created (`OmniCastErrorCode.negotiationFailed`) or the
  message cannot be sent. `WebRTCManager.waitForFirstAnswer()` completes when the first answer was applied.
- **Server full.** A node at its connection/memory limit answers new connections with `503 node_full`. The SDK reports
  `OmniCastErrorCode.nodeFull` (`isRetryable`, with `retryAfter`), and automatic reconnects wait at least that long.
  Behind a load balancer a retry lands on another node.
- Resumption needs the reconnect to reach the **same server node**; configure sticky routing (by room or user) at
  your load balancer if you run several nodes. A resume that reaches another node simply falls back to a rejoin.
- Leaving on purpose (`leaveRoom()` / `dispose()`) never resumes.

### Listing rooms

`client.fetchRooms()` always returns **your project's** rooms: over the authenticated WebSocket when connected (token
based, no secret in the app), otherwise over REST with the project key. `autoWatchRooms` and
`client.liveRoomsNotifier` use it. The unauthenticated `/rooms` endpoint only shows the server's default project.

### Upgrading from 0.0.x

- Tokens are no longer signed inside the app. Use `tokenProvider` (production) or `apiKey` + `apiSecret`
  (development). `jwtSecret` / `OmniCastTokenGenerator` still work **only** with `legacyLocalTokens: true`, for old
  single-project servers; those tokens carry no project and need the server's signing secret inside the app.
- `autoConnect` without a token cannot work on any server that requires authentication; pass `lobbyUserId` (and a
  token source) instead.
- Chat sender ids now come from the server, not from the message body.

---

## 🎥 Quick Start (Clean UI Layer - Zero Token Boilerplate)

### 1. Join a Live Room as a Viewer
Connects with `recvonly` audio/video transceivers. The SDK automatically generates and signs the session token internally:

```dart
await client.room.joinRoom(
  roomId: 'room_101',
  userId: 'viewer_user_88',
);
```

### 2. Start a Live Broadcast as a Host
Captures hardware camera & mic, enables Simulcast, and begins publishing stream:

```dart
await client.room.createRoom(
  roomId: 'room_101',
  userId: 'host_user_42',
  options: const RoomOptions(
    title: 'Acoustic Guitar Live 🎸',
    enableAudio: true,
    enableVideo: true,
    enableSimulcast: true,
    enableDynacast: true,
    maxCoHosts: 4,
  ),
);
```

### 3. Leave Room
Cleanly stops hardware capture, shuts down PeerConnection, and cleans up state:

```dart
await client.room.leaveRoom();
```

---

## 🖼️ Headless Video Rendering (`OmniCastVideoView`)

The `OmniCastVideoView` widget is lightweight and un-opinionated. It has no forced borders, backgrounds, or aspect ratios.

- **Lazy Renderer Allocation**: Allocates `RTCVideoRenderer` only when the widget is mounted in `initState`.
- **Aggressive Disposal**: Clears `srcObject = null` and disposes the renderer immediately in `dispose()` to prevent VRAM memory leaks.

```dart
// 1. Render Local Camera (Host / Co-Host preview)
OmniCastVideoView(
  mediaStreamManager: client.streamManager,
  userId: 'local', // or null
  mirror: true,
  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
)

// 2. Render Remote Host or Guest Stream
OmniCastVideoView(
  mediaStreamManager: client.streamManager,
  userId: hostUserId, // Remote peer ID
  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
  placeholder: const Center(
    child: CircularProgressIndicator(),
  ),
)
```

---

## 👥 Real-Time Viewer Tracking & Avatar Bar

`client.room` provides real-time tracking for viewer counts and participant avatars with **50ms micro-batching debouncing** to prevent UI thread jank in 10,000+ viewer streams:

```dart
class LiveViewerHeader extends StatelessWidget {
  final OmniCastClient client;

  const LiveViewerHeader({super.key, required this.client});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        // 1. Live Viewer Count Badge (Rebuilds atomically)
        ValueListenableBuilder<int>(
          valueListenable: client.room.totalViewerCount,
          builder: (context, count, _) {
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Text('👁️ $count', style: const TextStyle(color: Colors.white)),
            );
          },
        ),

        const SizedBox(width: 8),

        // 2. Horizontal Avatar List (Top active viewers in memory)
        Expanded(
          child: SizedBox(
            height: 36,
            child: ValueListenableBuilder<List<OmniCastParticipant>>(
              valueListenable: client.room.activeViewersList,
              builder: (context, viewers, _) {
                return ListView.builder(
                  scrollDirection: Axis.horizontal,
                  itemCount: viewers.length,
                  itemBuilder: (context, index) {
                    final user = viewers[index];
                    return Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: CircleAvatar(
                        radius: 16,
                        backgroundImage: user.avatarUrl != null ? NetworkImage(user.avatarUrl!) : null,
                        child: user.avatarUrl == null ? Text(user.displayName?[0] ?? '?') : null,
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
```

---

## 🏷️ Custom Dynamic Metadata (VIP Badges, Levels, Frames)

### Realtime profile on join: name, package, coins, entry animation (no extra API calls)

Give the profile once when you join. Everybody already in the room receives it **with** the join event, and people who
join later receive it in the room snapshot, so nobody has to call your API to draw a viewer.

```dart
await client.joinRoom(
  roomId: 'room_101',
  userId: 'user_777',
  displayName: 'Rafi',
  avatarUrl: 'https://cdn.example.com/u/777.png',
  metadata: {                                   // any JSON you like (max 4096 bytes, 32 keys)
    'package': 'diamond',
    'level': 50,
    'coins': 1200,
    'entry_effect': {'anim': 'lion', 'duration_ms': 3000},
  },
);

// Everybody else: a new person arrived, with everything needed to draw the entry banner.
client.onParticipantJoined.listen((p) {
  if (p.userId == myUserId) return;
  showEntryBanner(
    name: p.displayName ?? p.userId,
    avatar: p.avatarUrl,
    package: p.meta<String>('package'),
    animation: p.meta<Map<String, dynamic>>('entry_effect'),
  );
});

// The people list (already includes metadata, also for people who were there before you):
ValueListenableBuilder(
  valueListenable: client.activeViewersList,
  builder: (_, viewers, __) => ...viewers.map((p) => Text('${p.displayName} · ${p.meta<int>('coins')}')),
);
```

`p.meta<T>('key')` returns the value with its type, or `null` when it is missing or of another type.

### Room owner: create the room with a token from your backend, add your own metadata

Creating a room works like joining: the token comes from your backend (or the three-values setup), and the owner adds
metadata from the app, no other backend call. There are two kinds:

* **Owner profile** (`metadata`, `displayName`, `avatarUrl`): who the host is (package, level, frame...).
* **Room metadata** (`roomMetadata`): about the room itself (title, cover, tags, theme). Max 2048 bytes. It is also
  in the room list, so a lobby can draw room cards without another request.

```dart
await client.createRoom(
  roomId: 'room_101', userId: 'host_1', token: tokenFromMyBackend,
  displayName: 'DJ Rafi', avatarUrl: 'https://cdn.example.com/u/1.png',
  metadata: {'package': 'gold', 'level': 80},                       // owner profile
  roomMetadata: {'title': 'Friday night', 'cover': 'https://cdn.example.com/c.png', 'tags': ['music']},
);

// Everybody (viewers, late joiners) reads them without any API call:
client.hostProfile.value?.meta<String>('package');         // the owner's profile
client.roomMetadata.value['title'];                        // the room's metadata (ValueNotifier: rebuilds live)
for (final room in await client.fetchRooms()) { room.metadata['cover']; }   // the lobby list

// The owner changes them live; only the owner may change room metadata, everybody sees it at once.
client.updateRoomMetadata({'title': 'Saturday', 'tags': null});    // null removes a key
client.updateMyMetadata({'level': 81});                            // owner profile, same as any user
```

**Change it live** (new coin balance, level-up, new package). Only you can change your own profile; the room sees it at
once, and it is kept for people who join later:

```dart
client.updateMyMetadata({'coins': 90, 'old_key': null}); // merged; null removes a key
client.onParticipantUpdated.listen((p) => refreshBadge(p.userId, p.metadata));
```

Limits: at most two updates per second per user, 4096 bytes and 32 keys per profile. Too large throws
`OmniCastException(invalidMetadata)` before anything is sent.

**No backend needed for metadata.** Same model as LiveKit: your backend (or the three-values setup) only issues the
join **token**; the profile is passed by the app when it joins, and it works with any token, including one your
backend made without any metadata:

```dart
await client.joinRoom(roomId: 'room_101', userId: 'user_777', token: tokenFromMyBackend,
    displayName: 'Rafi', metadata: {'package': 'diamond', 'coins': 1200});
```

**Trust (optional):** what the app declares is a *claim*; a modified app could claim anything, so use it for display
(entry banner, badges), not for decisions. If a value must be guaranteed (VIP status, a paid package), have the
token issuer sign it: `trustedMetadata`, or `metadata` in the token request. Signed keys cannot be changed or removed
by the user. This is opt-in; skip it if you do not need it.

```dart
tokenProvider: (req) async => backend.issueToken(req)  // backend may add 'metadata' => [...] to the token request
```
```php
Http::withHeaders([...])->post(config('omnicast.url').'/api/auth/token', [
    'user_id'  => (string) $user->id, 'room_id' => $roomId, 'role' => 'viewer',
    'metadata' => ['package' => $user->package],   // optional, signed
]);
```
A coin balance shown only as a label can be sent with `updateMyMetadata`; if money depends on it, do not trust
the displayed value on the server side.


The SFU engine and SDK support custom arbitrary JSON metadata on joining or publishing. This allows you to attach gamer levels, VIP statuses, animated avatar frames, or entrance effects.

### 1. Send Metadata When Joining as a Viewer
```dart
await client.room.joinRoom(
  roomId: 'room_101',
  userId: 'user_777',
  token: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9...',
  metadata: {
    'level': 50,
    'is_vip': true,
    'badge': 'diamond',
    'frame_color': '#FFD700',
  },
);
```

### 2. Send Metadata When Broadcasting as Host
```dart
await client.media.startAsHost(
  roomId: 'room_101',
  userId: 'host_42',
  token: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9...',
  metadata: {
    'verified': true,
    'tag': 'Official Creator 🌟',
  },
);
```

### 3. Read Metadata & Render Custom VIP Badges / Levels in UI
```dart
ValueListenableBuilder<List<OmniCastParticipant>>(
  valueListenable: client.room.activeViewersList,
  builder: (context, viewers, _) {
    return ListView.builder(
      scrollDirection: Axis.horizontal,
      itemCount: viewers.length,
      itemBuilder: (context, index) {
        final viewer = viewers[index];
        final isVip = viewer.metadata['is_vip'] == true;
        final level = viewer.metadata['level'] ?? 1;

        return Stack(
          alignment: Alignment.bottomRight,
          children: [
            // User Avatar
            CircleAvatar(
              radius: 18,
              backgroundImage: viewer.avatarUrl != null ? NetworkImage(viewer.avatarUrl!) : null,
              child: viewer.avatarUrl == null ? Text(viewer.displayName?[0] ?? '?') : null,
            ),

            // VIP Badge Icon
            if (isVip)
              const Positioned(
                top: 0,
                right: 0,
                child: Icon(Icons.verified, size: 14, color: Colors.amberAccent),
              ),

            // Level Tag
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                color: isVip ? Colors.purple : Colors.blueGrey,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                'Lv.$level',
                style: const TextStyle(fontSize: 8, color: Colors.white, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        );
      },
    );
  },
)
```

---

## 🎛️ Media Quality, Simulcast & Dynacast

`client.media` provides control over video resolutions, multi-layer simulcast, and adaptive bandwidth optimization.

### 1. Video Resolution Presets (`VideoParameters`)
```dart
// Apply 1080p FHD preset
await client.media.setVideoParameters(VideoParameters.presetFHD1080p);

// Or 720p HD standard
await client.media.setVideoParameters(VideoParameters.presetHD720p);

// Or Custom Resolution & Framerate
await client.media.setVideoParameters(
  VideoParameters.custom(width: 1080, height: 1920, fps: 60, maxBitrate: 4500000),
);
```

### 2. Multi-Layer Simulcast (`'f'`, `'h'`, `'q'`)
When Simulcast is enabled, the broadcaster sends 3 spatial layers:
- `'f'` (Full HD / 1080p)
- `'h'` (Half HD / 720p)
- `'q'` (Quarter / 360p)

```dart
// Viewer requests specific quality layer:
client.media.setSimulcastLayer('h');
```

### 3. Dynacast (Smart Publisher Layer Muting)
If no viewers in the room are watching the full 1080p (`'f'`) layer, Dynacast automatically pauses sending that layer upstream, saving up to **60% upload bandwidth** for the host:

```dart
client.media.enableDynacast(true);
```

---

## 🔋 Battery & Hardware Lifecycle Optimization

`MediaController` integrates Flutter's `WidgetsBindingObserver`. When your mobile app is sent to the background (user switches apps or locks screen), it automatically pauses the camera to prevent phone overheating and battery drain:

```dart
// Enabled by default (autoPauseOnBackground: true)
// When app goes to background -> Pauses local camera track
// When app returns to foreground -> Resumes camera track seamlessly
```

### Performance & data usage (production notes)

What the SDK already does for you, with no code on your side:

| Area | Behaviour |
|---|---|
| Background | Remote video is switched off locally and the server is told to stop forwarding co-host video (`set_viewport` with no co-host); audio keeps playing, speaking-indicator polling stops, the publisher camera pauses. On resume the viewport is restored and each shown publisher gets one targeted keyframe request (never a room-wide one). |
| Polling | None while the socket is up: room changes are pushed. The snapshot is re-fetched once after the socket was re-established (resumed or not), and over REST every 4 s only while the socket is down (skipped in the background). The lobby refresh (`startWatchingRooms`) also skips the background and never stacks requests. |
| Keyframes | `requestKeyframe(targetUserId:)` asks for ONE publisher's keyframe. Requests are queued per publisher and sent one per 1.1 s (the server accepts one per second per client); a repeat for a publisher already waiting merges. |
| Viewport | The built-in stage widgets report the tiles they lay out; the SDK sends one debounced `set_viewport{visible_cohosts}` (see "Subscription control" below). `OmniCastNativeViewportTracker` feeds the same set. |
| Speaking indicator | Polls `getStats` every 300 ms (was 200), never two at once, and only rebuilds the UI when a rounded level changes. |
| Bitrate | The publisher respects `VideoParameters.maxBitrate` and `frameRate` (for example `presetQVGA240p` really caps at 200 kbps). Screen share defaults to 15 fps. |
| Reconnect | Backoff 1, 2, 3, 5, 8, 12, then 15 s (with jitter); a silent socket is replaced after 2x the heartbeat; ICE restarts run one at a time. |
| Logging | Silent in release. Forward errors to your crash reporter with `OmniCastLogger.onLog`. |

Options worth setting:

```dart
// Publishers running hot? H264 uses the hardware encoder (VP8 is software). Test on your target devices.
OmniCastClient.init(..., mediaConfig: const GlobalMediaConfig(preferredVideoCodec: 'H264'));

// Stages with several co-hosts: each guest publishes two layers (q half size, h full co-host size) and every viewer's
// tile asks the SFU for the layer that fits it. Off by default; it adds a send-only m-line when a viewer goes on stage,
// so test it on your devices first. The engine side is on automatically (see engine docs: STREAM_ALLOCATOR is separate).
OmniCastClient.init(..., mediaConfig: const GlobalMediaConfig(coHostSimulcast: true, enableAdaptiveStreaming: true));

// Low-data / low-heat publishing
await client.media.setVideoParameters(VideoParameters.presetQVGA240p);

// Keep SDK errors in production
OmniCastLogger.onLog = (level, message) => myCrashReporter.log('[$level] $message');
```

Note: when a co-host tile scrolls off screen (`OmniCastNativeViewportTracker`), the server stops sending that
co-host's **video** to this viewer and resumes it on a fresh keyframe when the tile returns. Audio, the host's video and
viewers that never report a viewport are unchanged. Needs a server with viewport gating (`docs/SESSION_HANDOFF.md`).

### Subscription control (which co-host video this phone receives)

The server forwards co-host video only for the users a client names, at most `MAX_SUBSCRIBED_VIDEO` (default 9) of them.
The name list is `set_viewport{visible_cohosts: [...]}`, and the SDK builds it from the tiles that are on screen:

* `OmniCastDynamicStage`, `OmniCastStageGrid` (default seat tiles), `OmniCastVideoCanvas` (co-host stage) and
  `OmniCastVideoView` (with a `mediaController`) report every remote tile they lay out, on the first frame and on every
  change, and release it when the tile unmounts. A stage with 10 seats and 3 visible co-host tiles sends exactly 3 ids.
* **Custom stages must report their tiles too.** Wrap each remote video tile in `OmniCastTileReporter(mediaController:
  client.media, userId: ..., child: ...)`, or call `client.media.registerTile(userId, owner, width: w)` /
  `unregisterTile(userId, owner)` yourself. Until a tile has been reported, the SDK sends nothing and the server picks
  its default set.
* The set is re-sent after the join, after every renegotiation and after a reconnect. An empty set is sent too: the wire
  has no "nothing", so the host's id stands in (it names no co-host).
* A tile of 360 logical px or less asks for the low simulcast layer (`request_layer{layer:'q', target_user}`); a bigger
  one hands the choice back (`auto`). The server's confirmation (`layer_switched`) is in
  `client.media.appliedLayersNotifier`.
* `slot_map` (slot-mode subscriptions) is not handled yet: the engine does not send it.

### Remote video is matched by exact user id

`getRenderer(userId)` and `getRemoteStream(userId)` return the video of exactly that user, or `null` while it has not
arrived (show your avatar). They never fall back to a similar-looking id (`user_1` is not `user_10`), to the host or to
the first stream. The engine's `streams` map (`new_cohost`, `room_info_sync`) tells which stream carries whose media; ids
with characters the engine rewrites in stream ids (`mina@x.com` travels as `mina_x_com`) resolve through it, or through the
sanitized form. Every remote renderer is released when you leave, close, are kicked or a join is refused, and a single
user's renderer when they leave the stage.

### Viewer count and presence

The audience size is one number, `total_viewers ?? count ?? viewers_count`, from `presence_update`, `room_info_sync` or
the legacy `viewer_update`. It is never the length of `client.activeViewersList`, which is capped at 200 profiles.
`presence_update{joined, left, total_viewers}` updates the list and the count in one place. Identity and role of a
`user_joined` (host and co-hosts) come from the envelope the server stamped, never from the payload, and the SDK sends no
`user_joined` / `user_left` of its own.

Rebuilds: `RoomState.chatHistoryNotifier`, `recentGiftsNotifier` and `viewersCountNotifier` change only with their own
data, and the seat notifiers only when the seats really changed, so a chat message, gift or viewer join does not rebuild
the stage. `OmniCastStageBuilder` rebuilds on seat changes only; a custom builder that shows mute or camera state should
listen to `client.state` itself.

---

## 🎤 Multi-Guest Stage & Co-Hosting

Co-hosting uses **Seamless In-Place SDP Renegotiation**. Upgrading a viewer to co-host does **NOT** drop or recreate the WebRTC connection:

```dart
// Host invites viewer to stage
client.seats.inviteToCoHost('viewer_user_99', seatIndex: 1);

// Viewer accepts invitation and seamlessly turns on camera & mic
await client.seats.acceptCoHostInvite(video: true, audio: true);

// Host can demote guest back to viewer without kicking them from room
client.seats.demoteToViewer('cohost_user_99');

// Host can spotlight/pin a guest to the main stage for all viewers
client.seats.pinToMainStage('cohost_user_99');
```

---

## 🎁 Chat, Gifts & Animated Overlay

### 1. Send Chat & Virtual Gifts
```dart
client.interaction.sendChat('Hello everyone! Amazing stream ❤️');
```

**Gifts are money, so your backend is in charge.** The app only *asks*; your backend deducts the coins and tells the
OmniCast server (`POST /api/gift`, see `../docs/LARAVEL_INTEGRATION.md` for a complete Laravel example), and the server shows
the gift to everybody in the room (both rooms during a PK battle). Tell the SDK how to reach your backend **once**:

```dart
final client = await OmniCastClient.init(
  config: OmniCastConfig.fromServer(
    serverUrl: 'https://live.example.com',
    tokenProvider: myTokenProvider,
    // Called whenever the user sends a gift (from the built-in sheet or from your own UI).
    giftHandler: (GiftRequest r) async {
      // r.transactionId  your idempotency key: send it to your backend; retrying with it never double-charges
      // r.giftId, r.giftName, r.coinPrice, r.amount, r.totalCoins
      // r.targetUserId   the host who receives it (in a PK battle: the one the user picked)
      final res = await myApi.post('/live/gift', r.toJson());
      if (res.ok) return const GiftResult.ok();
      return GiftResult.failed(res.message ?? 'Could not send the gift', retryable: res.status >= 500);
    },
  ),
);
// or later, e.g. after login:  client.giftHandler = (r) async { ... };
```

The SDK takes care of the rest: a double tap sends once, a slow backend times out (15 s) as a *retryable* failure,
an exception becomes a failure instead of crashing, and every attempt is reported on `client.onGiftOutcome`.

**Use the built-in sheet, restyle it, or build your own UI:**

```dart
// 1. built in, with your gift list
OmniCastGiftingBottomSheet.show(context, client: client, gifts: myCatalog);

// 2. same sheet, your look and words (every part is replaceable; all arguments are optional)
OmniCastGiftingBottomSheet.show(
  context,
  client: client,
  gifts: myCatalog, // VirtualGiftItem(id, name, emoji, coinPrice, iconUrl, soundUrl, animationUrl, metadata)
  theme: const OmniCastGiftSheetTheme(backgroundColor: Colors.black, accentColor: Colors.purple),
  labels: const OmniCastGiftSheetLabels(title: 'উপহার পাঠান', send: '{price} কয়েন পাঠান'),
  itemBuilder: (context, gift, selected, select) => MyGiftTile(gift, selected, onTap: select),
  sendButtonBuilder: (context, s) => MySendButton(label: s.label, loading: s.sending, onTap: s.onSend),
  // also: headerBuilder, targetBuilder (who gets it in a PK battle), errorBuilder, showBalance, closeOnSuccess,
  //       onResult(GiftOutcome), onGiftSent
);

// 3. your own UI, no sheet at all
final outcome = await client.submitGift(
  giftId: 'rose', giftName: 'Rose', coinPrice: 5, amount: 3,
  targetUserId: 'host-B', // optional: the other host in a PK battle
);
if (!outcome.success) {
  showError(outcome.result.message);            // your backend's message
  if (outcome.result.retryable) {
    await client.retryGift(outcome.request);    // SAME transaction id: the user is never charged twice
  }
}
// disable your button while  client.isSendingGift.value  is true  (it is a ValueListenable<bool>)
```

If you set no `giftHandler`, gifts go over the WebSocket, which the server only accepts in development
(`GIFT_WS_MODE=trust`); otherwise it answers `gift_forbidden` (`client.onGiftRejected`). The old
`onSendGift` callback still works, but `giftHandler` is typed, awaited and reports failures.

### 2. Gift Banner Overlay Widget (`GiftOverlayManager`)
Wrap your live stream in `GiftOverlayManager`. When gifts arrive, animated sliding banners with combo counters (`x5`) slide in and auto-dismiss after 3 seconds:

```dart
GiftOverlayManager(
  giftStream: client.interaction.onGiftReceived,
  displayDuration: const Duration(seconds: 3),
  child: OmniCastVideoView(
    mediaStreamManager: client.streamManager,
    userId: hostId,
  ),
)
```

---

## 🎨 Make it yours: what you can customize

Everything is **headless first**: all state is exposed as streams and `ValueNotifier`s, and every ready-made widget is
optional. Use as much or as little as you like.

| You want to... | Use |
|---|---|
| Send gifts through **your backend** | `OmniCastConfig.giftHandler` / `client.giftHandler` (see "Chat, Gifts") |
| Restyle or rebuild the gift sheet | `OmniCastGiftingBottomSheet` arguments `theme`, `labels`, `itemBuilder`, `sendButtonBuilder`, `targetBuilder`, `headerBuilder`, `errorBuilder` |
| Use your own gift UI | `client.submitGift`, `client.retryGift`, `client.onGiftOutcome`, `client.isSendingGift` |
| Redraw chat lines (or only the gifts) | `OmniCastLiveChat(eventBuilder: (context, LiveChatEvent e) => ... or null for the default)`, `joinedText`, `leftText` |
| Draw gift banners yourself | listen to `client.onGift` (`GiftEvent`: sender, gift, coins, `targetUserId`, host total) |
| Build your own chat | `client.onChat`, `client.state.chatHistory`, `client.interaction.sendChat` |
| Build your own PK screen | `client.onPKStarted / onPKScoreUpdated / onPKEnded`, `client.state.pkState`, `client.state.activePK`, video via `client.streamManager` |
| Show your own error messages | `client.onError` (typed `OmniCastErrorCode`s), `client.onGiftRejected` |
| Know what the connection is doing | `client.state.connectionState`, `client.onSessionResumed` |
| Draw the lists / stage / seats | `OmniCastLiveRoomsBuilder`, `OmniCastStageBuilder`, `OmniCastStageGrid(emptySeatBuilder: ...)` |

Your backend receives the business events as webhooks (`GiftSent`, `PKStarted`, `PKEnded`, `RoomStarted`, ...) so your
ledger, leaderboards and notifications never depend on the app being open.

---

## ⚔️ Host vs Host PK Battle System

Connect two hosts from different rooms into a unified split-screen battle with real-time score tracking:

### What a battle looks like to your users
1. **Host A challenges** a live room: `client.sendPKRequest(targetRoomId: ...)`. If the other room is not live or is
   already battling, A gets a typed error on `client.onError` (`pkTargetNotFound` / `pkUnavailable`).
2. **Host B receives** `client.onPKRequested` (a `PKRequest`) and answers with `client.acceptPK(request)` or
   `client.rejectPK(request)`. A declined challenge arrives at Host A on `client.onPKRejected`.
3. **On accept the battle starts in both rooms** (`client.onPKStarted`, written from the receiving room's point of
   view: `hostScore` = my room). A's video **and audio** appear in B's room and B's in A's room, for the hosts *and*
   for every viewer; both hosts keep being sent normally. Opponent media arrives as `pk-<hostId>` streams: use
   `OmniCastPKBattleView`, or `client.streamManager` with `opponentUserId` for your own layout.
4. **Everybody can gift either host.** Your gift sheet sends the coins through *your backend* (`onSendGift` receives
   the receiving host, see "Gifts"). The server credits that host's room, updates both score bars
   (`client.onPKScoreUpdated`) and every viewer in both rooms gets the gift banner (`client.onGift`, with
   `targetUserId` = receiving host).
5. **Comments are shared** while the battle runs: viewers of both rooms read each other's comments in their normal
   chat (`client.onChat` / `client.state.chatHistory`). Messages already shown stay after the battle; new ones stay in
   their own room again.
6. **A viewer who enters mid-battle** sees the battle immediately: both hosts, the score, and `client.state.activePK`
   is set (the server sends the battle with the room state).
7. **Either host ends it** with `client.endPK()`, or it ends when a room closes. Both rooms get `client.onPKEnded`,
   the opponent's video is removed and the rooms are independent again.

Your backend receives `PKStarted`, `GiftSent` (with the battle id and receiving host) and `PKEnded` (final scores and
winner) as webhooks, see `docs/PK_BATTLE.md` in the server repository.

The opponent's **room id** is what identifies them. If you only pass `targetHostId` it is used as the room id, which is
right when your app names a host's room after the host.

Not provided by the server yet: a battle countdown (`onPKTimerTick`) and a punishment phase. `durationSeconds` is
informational, so keep the clock in your app and call `client.endPK()` when time is up.

### 1. Challenge & Accept PK
```dart
// Host A: challenge the host of another LIVE room
client.sendPKRequest(targetRoomId: 'room_opponent_202', targetHostId: 'host_opponent_99');

// Host B: a challenge arrives; show a dialog, then answer it
client.onPKRequested.listen((request) {
  // request.fromRoomId / request.fromHostId identify the challenger
  if (userTappedAccept) {
    client.acceptPK(request);   // the server starts the battle in both rooms
  } else {
    client.rejectPK(request);   // the challenger gets client.onPKRejected
  }
});

client.onPKStarted.listen((battle) => showSplitScreen(battle));
client.onPKEnded.listen((_) => hideSplitScreen());
client.endPK(); // either host
```

### 2. Render Split-Screen PK View (`OmniCastPKBattleView`)
```dart
OmniCastPKBattleView(
  mediaStreamManager: client.streamManager,
  hostUserId: 'my_host_id',
  opponentUserId: client.state.pkState.opponentUserId ?? '',
  pkState: client.state.pkState,
  hostDisplayName: 'Alice (Host)',
  opponentDisplayName: 'Bob (Opponent)',
)
```

### 3. Dynamic Animated Score Bar (`PKScoreProgressBar`)
```dart
PKScoreProgressBar(
  pkState: client.state.pkState,
  height: 28.0,
  hostGradient: const LinearGradient(colors: [Color(0xFF00C6FF), Color(0xFF0072FF)]),
  opponentGradient: const LinearGradient(colors: [Color(0xFFFF0844), Color(0xFFFFB199)]),
)
```

---

## 📱 Full Complete Working Screen Example

Here is a full, copy-pasteable Flutter live streaming screen demonstrating video rendering, real-time viewer bar, chat list, and gift animations:

```dart
import 'package:flutter/material.dart';
import 'package:omnicast_client/omnicast_client.dart';

class LiveStreamScreen extends StatefulWidget {
  final String roomId;
  final String userId;
  final bool isHost;

  const LiveStreamScreen({
    super.key,
    required this.roomId,
    required this.userId,
    this.isHost = false,
  });

  @override
  State<LiveStreamScreen> createState() => _LiveStreamScreenState();
}

class _LiveStreamScreenState extends State<LiveStreamScreen> {
  late final OmniCastClient client;
  final TextEditingController _chatController = TextEditingController();
  bool _isReady = false;

  @override
  void initState() {
    super.initState();
    _initSDK();
  }

  Future<void> _initSDK() async {
    // 1. Initialize SDK (Server credentials passed once)
    client = await OmniCastClient.init(
      hostUrl: 'wss://omnilive.lolipoplive.top/ws',
      apiUrl: 'https://omnilive.lolipoplive.top/api',
      apiKey: 'YOUR_API_KEY',
      apiSecret: 'YOUR_API_SECRET',
      jwtSecret: '<server JWT secret - never put this in an app>',
    );

    // 2. Join or Host directly - the SDK signs and verifies the token internally!
    if (widget.isHost) {
      await client.room.createRoom(
        roomId: widget.roomId,
        userId: widget.userId,
        options: const RoomOptions(enableSimulcast: true, enableDynacast: true),
      );
    } else {
      await client.room.joinRoom(
        roomId: widget.roomId,
        userId: widget.userId,
      );
    }

    if (mounted) setState(() => _isReady = true);
  }

  @override
  void dispose() {
    client.dispose();
    _chatController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_isReady) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator(color: Colors.white)),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: GiftOverlayManager(
        giftStream: client.interaction.onGiftReceived,
        child: Stack(
          children: [
            // 1. Fullscreen Video (Local Host Camera or Remote Stream)
            Positioned.fill(
              child: OmniCastVideoView(
                mediaStreamManager: client.streamManager,
                userId: widget.isHost ? 'local' : (client.state.hostId ?? 'remote_peer'),
                mirror: widget.isHost,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
              ),
            ),

            // 2. Top Header: Viewers & Coins
            Positioned(
              top: 48,
              left: 16,
              right: 16,
              child: Row(
                children: [
                  // Viewer count badge
                  ValueListenableBuilder<int>(
                    valueListenable: client.room.totalViewerCount,
                    builder: (context, count, _) => Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text('👁️ $count', style: const TextStyle(color: Colors.white)),
                    ),
                  ),
                  const SizedBox(width: 8),

                  // Active Viewers Avatars
                  Expanded(
                    child: SizedBox(
                      height: 32,
                      child: ValueListenableBuilder<List<OmniCastParticipant>>(
                        valueListenable: client.room.activeViewersList,
                        builder: (context, viewers, _) => ListView.builder(
                          scrollDirection: Axis.horizontal,
                          itemCount: viewers.length,
                          itemBuilder: (context, i) => Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: CircleAvatar(
                              radius: 16,
                              backgroundColor: Colors.indigoAccent,
                              child: Text(viewers[i].displayName?[0] ?? '?', style: const TextStyle(fontSize: 12)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // 3. Bottom Chat List
            Positioned(
              left: 16,
              right: 100,
              bottom: 80,
              height: 200,
              child: StreamBuilder<ChatMessage>(
                stream: client.interaction.chatStream,
                builder: (context, snapshot) {
                  final messages = client.state.chatHistory;
                  return ListView.builder(
                    itemCount: messages.length,
                    itemBuilder: (context, index) {
                      final chat = messages[index];
                      return Container(
                        margin: const EdgeInsets.symmetric(vertical: 2),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.black45,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: RichText(
                          text: TextSpan(
                            children: [
                              TextSpan(text: '${chat.senderName}: ', style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.amberAccent)),
                              TextSpan(text: chat.text, style: const TextStyle(color: Colors.white)),
                            ],
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
            ),

            // 4. Bottom Controls & Send Gift
            Positioned(
              left: 16,
              right: 16,
              bottom: 20,
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _chatController,
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        hintText: 'Say something...',
                        hintStyle: const TextStyle(color: Colors.white54),
                        filled: true,
                        fillColor: Colors.black54,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(24)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      ),
                      onSubmitted: (text) {
                        if (text.trim().isNotEmpty) {
                          client.interaction.sendChat(text.trim());
                          _chatController.clear();
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),

                  // Gift Button
                  IconButton(
                    icon: const Icon(Icons.card_giftcard, color: Colors.amberAccent, size: 28),
                    onPressed: () {
                      client.interaction.sendGift(
                        giftId: 'rose_1',
                        giftName: 'Rose 🌹',
                        amount: 1,
                        coinValue: 10,
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
```

---

## 📄 License

This SDK is distributed under the MIT License. See [LICENSE](LICENSE) for details.
