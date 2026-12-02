## Unreleased

**Signaling and WebRTC core (audit FL-1, FL-4, FL-5, FL-8, FL-9, FL-15)**
* Glare no longer deadlocks: a server offer during `have-local-offer` rolls our offer back, is answered at once, and a
  host or co-host sends a fresh `publish` offer (`WebRTCManager.onOwnOfferRolledBack`; a viewer never re-sends
  `join_room`, which would build a second server PeerConnection). The fresh offer also follows when applying the
  server's offer fails after the rollback.
* ICE restart on an existing session sends `ice_restart` (was `join_room` / `create_room` with an SDP, and the unknown
  `ice_restart_request`). After a reconnect without resume the host sends `create_room`, a co-host `publish`, a viewer
  `join_room`.
* A silent WebSocket is detected (`SignalingClient.livenessTimeout`) and replaced; native sockets send ping frames;
  `OmniCastClient.notifyNetworkChanged()` replaces the socket on a connectivity change.
* Inbound signaling messages are processed strictly in arrival order (a large offer can no longer be overtaken by the
  candidate that follows it).
* Remote ICE candidates go through the SDP queue; candidates of a not yet applied description (other `ufrag`) are held.
* `createRoom` / `joinRoom` throw and reset the room state when connect, offer creation or send fails; new
  `OmniCastErrorCode.negotiationFailed`; `WebRTCManager.waitForFirstAnswer()`.

**Media, widgets and room state (audit FL-2, FL-3, FL-6, FL-7, FL-10 to FL-14)**
* `request_layer` carries `target_user` (and `rid`) in the payload, as the engine reads it; `layer_switched` is handled
  (`MediaController.appliedLayersNotifier`).
* Subscription control: the stage widgets report their tiles (`OmniCastTileReporter`, `MediaController.registerTile`);
  `set_viewport` now sends `visible_cohosts` (was `visible_speakers`), on the first frame, after join, renegotiation and
  reconnect, and never skips an empty set. Tiles of 360 px or less request the `q` layer.
* Remote renderers and streams are matched by exact id (no substring, digit, host or first-renderer fallback) and keyed by
  the engine's `streams` map. `MediaStreamManager.clearRemote()` runs on leave, close, kick, refused join and before every
  join/create; `removeRemoteUser` on `cohost_left`, a vacated seat and a removed track.
* `user_joined` identity and role come from the envelope only; the SDK no longer sends `user_joined` / `user_left`.
  `SignalingMessage` gained `role`, `displayName`, `avatarUrl`, `totalViewers`.
* No periodic room polling while the socket is up (was every 15 s, WebSocket plus REST): one sync after a reconnect,
  REST only while the socket is down. `RoomManager.syncRoomState()`; `roomSyncInterval` is removed.
* One viewer-count rule (`total_viewers ?? count ?? viewers_count`), one handler, `presence_update` support.
* `RoomState` gained `chatHistoryNotifier`, `recentGiftsNotifier`, `viewersCountNotifier`; seat notifiers skip no-op
  updates; `OmniCastStageBuilder` listens to seats only.
* Background: `set_viewport` pauses co-host video, resume restores it and asks each shown publisher for one keyframe.
  `requestKeyframe` is a per-publisher queue (one request per 1.1 s) and is never room-wide.

## 0.3.0

**Profile metadata (name, package, coins, entry effect)**
* `joinRoom` / `createRoom`: `displayName`, `avatarUrl`, `metadata` and `trustedMetadata` (signed into the token by the
  server; users cannot change those keys).
* `OmniCastParticipant.meta<T>(key)`. The join event of the real server nests the profile in `participant`; the SDK
  now reads it (metadata of people who joined used to be lost when the server's own join event replaced yours).
* Room owner: `createRoom(roomMetadata: ...)` (also `media.startAsHost`), `client.roomMetadata`, `client.updateRoomMetadata(patch)`
  (owner only), `client.hostProfile`; room lists carry `metadata`. Server: `room_metadata` at creation, `room_metadata_update`
  (owner only, 2048 bytes, 2/s), included in room snapshots and `/rooms`.
* New: `client.updateMyMetadata(patch)`, `client.onParticipantUpdated`, `OmniCastErrorCode.invalidMetadata`.
* Server: `user_metadata_update` is validated (4096 bytes, 32 keys), rate limited (2/s), stored in the room so late
  joiners see current values, and broadcast with the full metadata. `POST /api/auth/token` accepts `metadata`.

Compatibility: the server now reports `protocol_version` and `min_sdk_protocol` in `GET /health`, and
`OmniCastClient.checkServerCompatibility()` compares them with `OmniCastVersion.protocol` (1). A pair is compatible
when `min_sdk_protocol <= SDK protocol`. Breaking wire changes bump the protocol and raise `min_sdk_protocol` only after
the old SDKs are retired.

* `OmniCastDynamicStage` rebuilds only when who is on stage (or their mute/camera/renderer state) changes, not for
  every chat message, gift or viewer join.


Performance, battery and data-usage hardening.

* Keyframe requests are rate limited (a burst used to make the host encode a keyframe per request); video views ask
  once per newly attached stream instead of on every manager notification.
* Room sync polling: 15 s while connected (was a WebSocket + REST request every 4 s), paused in the background,
  never overlapping. Lobby refresh skips the background and never stacks requests.
* `AudioLevelDetector`: 300 ms default, single in-flight `getStats`, publishes only on rounded changes,
  `suspend()` / `resume()`. `WebRTCStatsMonitor` also single in-flight.
* Background: remote video is switched off and restored on resume (`MediaStreamManager.setRemoteVideoSuspended`).
* `setRemoteTrackVisibility` now sends one debounced `set_viewport` (the event the server implements) instead of
  `track_pause` / `track_resume`, which the server did not handle.
* Crash/leak fixes: concurrent renderer creation no longer leaks a texture; concurrent `initializePeerConnection`
  calls share one connection; `OmniCastVideoView` stops drawing a disposed renderer and follows `userId` changes;
  `onTrack` errors are contained; ICE restart no longer dereferences a room that was left meanwhile and runs one at a
  time.
* Publisher honours `VideoParameters.maxBitrate` / `frameRate`; screen share defaults to 15 fps.
* New: `GlobalMediaConfig.preferredVideoCodec` (`'H264'` for hardware encoding), `OmniCastLogger.onLog`; warnings and
  errors are silent in release builds.
* Reconnect backoff grows to 15 s.

## 0.2.0

Compatibility release for the hardened OmniCast server (session resumption, per-node limits, secure gifts).

**Fixed**
* `sendGift` never reached the server's gift handler: it used the event `gift_processed`, which the server does not
  route. It now sends `gift`, with `coins` (amount x coinValue, instead of the item count), `target_host_id` and a
  `transaction_id`.
* `SignalingClient.handleRawMessage` returned before the message was processed.
* Reconnect delays now carry +-20% jitter so a node restart does not make every client return in the same instant.

**Customizing gifts and UI**
* `OmniCastConfig.giftHandler` / `client.giftHandler`: ONE typed place where your backend sends gifts
  (`GiftRequest` -> `GiftResult`). `client.sendGiftRequest` / `submitGift` / `retryGift`, `client.onGiftOutcome`,
  `client.isSendingGift`. Double taps are sent once, slow backends time out as retryable, exceptions never escape, and
  a retry reuses the transaction id (idempotent end to end).
* `OmniCastGiftingBottomSheet` rewritten for customization: `theme`, `labels` (translate every text), and builders for
  items, header, PK target selector, send button and error; loading and error states with Retry; works with the
  handler. `VirtualGiftItem` gained `iconUrl`, `soundUrl`, `animationUrl`, `metadata`. `onSendGift` still works
  (deprecated).
* `OmniCastLiveChat`: typed `eventBuilder` (`LiveChatEvent`; null = default look), `joinedText`/`leftText`, and its
  stream subscriptions are cancelled on dispose (they leaked before).

**PK battles (server contract)**
* The SDK and the server disagreed on the PK field names, so a battle could not start from the SDK: the challenge and
  the accept named the opponent in fields the server never read, and `pk_started` / `pk_score_update` were parsed
  into empty ids and 0:0 scores. Both now speak the server's contract, verified with messages captured from the real
  server (`test/pk_server_contract_test.dart`) and with a live check.
* New: `onPKRequested` (typed `PKRequest`), `acceptPK(request)`, `rejectPK(request)`, `onPKRejected`.
* New errors `pkTargetNotFound` and `pkUnavailable`: a challenge to a room that is not live, or a room that is already
  battling, now reports instead of being dropped silently.
* **The full PK scenario now works end to end** (server and SDK verified together): both hosts are visible and
  audible in both rooms; a viewer who joins mid-battle sees the battle (`RoomState` reads the server's `pk_state`);
  comments of both rooms are shown (once) and stay after the battle; gifts for either host update both score bars
  and show the gift banner in both rooms (`GiftEvent.targetUserId` = receiving host).
* Opponent media arrives as `pk-<hostId>` streams and is mapped to the real opponent user id; the opponent's renderer
  is released when the battle ends.
* Viewers see **their own room's** score as `myScore` (it was swapped for viewers before).
* Chat: a comment echoed back by the server, or delivered twice, is shown once; ids are unique per sender.
* `OmniCastGiftingBottomSheet`: `onSendGift` now gets `targetUserId` (the receiving host in a battle) first.
* Removed the `subscribe_cross_room` message: the server injects the opponent's tracks itself.
* `acceptPKRequest` / `rejectPKRequest` require the challenger's room id (`PKRequest.fromRoomId`).
* Not provided by the server yet: battle countdown (`onPKTimerTick`) and punishment phase.

**Added**
* **Session resumption**: the SDK keeps the server's `resume_token` (`session_info`), reconnects with
  `?resume=<token>` and lets the server restore the same PeerConnection with its own ICE restart. It rejoins only
  when the server cannot resume. New: `OmniCastClient.onSessionResumed`, `SignalingClient.resumeToken`,
  `resumeAttempted`, `isResuming`, `waitForResume()`. The SDK no longer starts a competing ICE restart while the
  server is resuming (no SDP glare).
* **Gift refusals are visible**: `OmniCastClient.onGiftRejected` (`GiftRejection`) and typed errors
  `OmniCastErrorCode.giftNotAllowed`, `invalidGift`, `giftUnavailable`.
* `sendGift(..., transactionId:)` returns the transaction id used; the server credits a transaction id once.
* `OmniCastErrorCode.nodeFull` + `OmniCastError.retryAfter` for `503 node_full`; reconnects honour `Retry-After`.
* `OmniCastGiftingBottomSheet.sendOverWebSocket` (set to false when your backend credits gifts via `POST /api/gift`),
  and `show()` now accepts `gifts`, `onSendGift`, `onGiftSent`.
* `GiftEvent.fromJson` understands the server's own `gift_processed` broadcast (`coins`, `new_score`).
* Live protocol tests: `test/integration/live_protocol_test.dart`.

**Behaviour changes**
* With the server default `GIFT_WS_MODE=off`, gifts sent from the app are refused (`giftNotAllowed`). Credit gifts
  from your backend through `POST /api/gift` (see README, "Gifts"), or run development servers with
  `GIFT_WS_MODE=trust`.
* `InteractionManager.sendGift` / `OmniCastClient.sendGift` return `String` (the transaction id) instead of `void`.
  Existing calls compile unchanged.
* Session tokens and resume tokens are redacted from all logs and error text.

## 0.1.0

Multi-project (multi-tenant) server support and secure authentication.

**Breaking**
* Tokens are no longer signed inside the app by default. Configure `tokenProvider` (production), or `apiKey` +
  `apiSecret` (development; the SDK requests project-bound tokens from the server). The old behaviour is available
  only through `legacyLocalTokens: true`.
* `createRoom` / `joinRoom` / `startAsHost` throw `OmniCastException` for invalid ids and when no token source exists.
* `OmniCastApi.defaultHeaders` no longer sends the API key as `Authorization: Bearer`.

**Added**
* `OmniCastConfig.tokenProvider`, `OmniCastCredentials`, `OmniCastTokenRequest`, `OmniCastAuth`.
* TURN servers issued with the token (or fetched once) are applied automatically.
* `OmniCastClient.onError` / `SignalingClient.onError` with typed `OmniCastError` (`tenantLimitExceeded`, `roomFull`,
  `forbiddenRoom`, `forbiddenPublish`, `rateLimited`, `userBanned`, `unauthorized`, `tenantSuspended`, ...).
* A refused join/publish tears the local session down instead of leaving the app in a phantom room.
* `OmniCastClient.fetchRooms()` / `SignalingClient.requestRoomList()`: project-scoped room list over the socket.
* `lobbyUserId` on `init` to open an authenticated lobby connection.
* Token refresh on reconnect; reconnect stops when the server rejects the token (401/403) instead of looping.
* Local validation of room/user ids (`OmniCastIds`).

**Fixed / security**
* Chat `senderId` is taken from the server envelope; a client can no longer impersonate another sender in the UI.
* Session tokens are redacted from logs and error messages.
* `OmniCastApi.getLiveRooms` uses the project-scoped authenticated listing when a project key is configured.
* Removed real-looking credentials from the README.
