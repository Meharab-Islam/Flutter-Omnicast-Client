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
