# TwoTins client

Flutter client (iOS, Android) of the end-to-end encrypted messenger TwoTins: 1:1 chats on Signal's libsignal
(post-quantum PQXDH and the SPQR ratchet), closed group chats on libsignal sender keys, encrypted attachments,
sign-in with passkeys. The app is in testing.

The server is not public. This repository is the complete source of the client; see [`BUILDING.md`](BUILDING.md).

## License
AGPL-3.0-only with an additional permission for app stores: [`LICENSE`](LICENSE), [`LICENSE-EXCEPTION.md`](LICENSE-EXCEPTION.md).
Third-party components: [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).
Building a release and publishing its source: [`BUILDING.md`](BUILDING.md).

The app shows its license, the third-party licenses and a link to the source of its version in Settings → About.
Open before an Android build is given to third parties: the non-free Google libraries in it (see the notices).

## Run
The project pins Flutter 3.50.3 in `.fvmrc`. Run `fvm install`
once, then use `fvm flutter` instead of the global `flutter` command. VS Code
uses the SDK at `.fvm/flutter_sdk` after FVM has set it up.

Needs rustup (Rust pinned to the version in `native/rust-toolchain.toml`, now 1.100.1, with the Android targets `aarch64-linux-android` and `x86_64-linux-android`) and `protoc`
next to Flutter: the Android build compiles the Rust crypto core through Cargokit. Only 64-bit ABIs are built:
pass `--target-platform android-arm64,android-x64` to `flutter build apk` (32-bit `android-arm` would need the
`armv7-linux-androideabi` Rust target, which is not set up).
```bash
flutter pub get
flutter run --dart-define=API_BASE_URL=https://<your-domain>
(cd native && cargo build --release)   # host library for flutter test
flutter test
```
`scripts/docker-check.sh` runs everything in Docker: Rust core, analyze, unit tests, Android release APK. With
`SERVER_DIR=<dir>` (a directory with the Dockerfile of a compatible server) it also runs the end-to-end tests in
`test/integration`; without a server they are skipped. They use `DevPasskeyGateway` from `lib/auth/dev_passkey.dart`.

Passkeys work only on an HTTPS domain associated with the app. Plain `localhost` is not enough.
The app id is **`app.twotins.messenger`** on both platforms (iOS bundle id, Android `applicationId` and `namespace`);
the official server's RP ID is `twotins.app`.
- **Android:** the server must serve `/.well-known/assetlinks.json` with the package name and the fingerprint of
  the signing certificate (debug or release).
  Nothing else is needed in the app: `passkeys_android` uses Credential Manager, which checks `assetlinks.json`
  on the RP ID for the package name and signing certificate (no `asset_statements` in the manifest).
  Requires Android 9+ (`minSdk 28`) with a screen lock and a Google account or another password manager.
- **iOS:** the *Associated Domains* entitlement `webcredentials:twotins.app` is in `ios/Runner/Runner.entitlements`
  (Release, Profile) and `ios/Runner/RunnerDebug.entitlements` (Debug, also with `?mode=developer`). The server must serve
  `apple-app-site-association` with `<TeamID>.<bundle id>`.
  Requires iOS 16+.
- **Dev passkey:** for local development on simulators, `--dart-define=DEV_PASSKEY=true` enables a software ES256
  passkey (`DevPasskeyGateway`) in **debug** builds only (if passed to a release or profile build, the app refuses to
  start and logs an error). It does not verify domain association and is strictly for development — never for real data.

## Run locally on a Mac (simulators)
For a fresh Flutter installation, run `flutter precache --ios` before `pod install`.
The iOS deployment target is 16.0. Xcode 27 opens simulators in Device Hub.

**JDK for Android builds:** JDK 17 or newer (AGP 9.3 requires 17; `scripts/docker-check.sh` builds on 17).
Any of these works: `brew install openjdk@17` (or `openjdk@21`), or the JBR bundled with Android Studio.
Flutter picks the JDK from `flutter config --jdk-dir` first, then Android Studio's JBR, then `JAVA_HOME`;
`flutter doctor -v` shows which one it uses. To pin one:
```bash
flutter config --jdk-dir "$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"   # Homebrew
flutter config --jdk-dir "/Applications/Android Studio.app/Contents/jbr/Contents/Home"     # Android Studio JBR
```
Gradle run directly (`cd android && ./gradlew …`) uses `JAVA_HOME` instead.
Release builds (`flutter build apk --release`, `flutter run --release`) run Android lint
(`lintVitalAnalyzeRelease`), which debug builds skip; the full docker-check builds a release APK to cover it.
AGP 9.3.0–9.3.1 lint crashes on JDK 17 (`NoSuchMethodError: java.util.List.removeLast()` in `CommentDetector`,
fixed in 9.3.2), so keep `com.android.application` in `android/settings.gradle.kts` at 9.3.2 or newer.

## Languages
English (primary, fallback for every other locale) and Russian.
Strings live in `lib/l10n/`: `S` declares them, `StringsEn` and `StringsRu` implement them.
A missing translation is a compile error. A new string means one getter in `S` and one in each language.

## App icon
Two overlapping letters T: moss `#3E4A34`, ochre `#8C5A2B` on cream `#EFE8D8`. Where they overlap the color is
`#87592C` (ochre at 0.93 opacity over moss, stored as an opaque color). Sources are in `assets/icon/`:
`app_icon.svg` (full icon, 100x100), `app_icon_foreground.svg` and `app_icon_monochrome.svg` (Android adaptive
icon layers, 108x108 dp, letters scaled by 0.74 about the center so they stay in the 66 dp safe zone).
- **iOS:** `AppIcon.appiconset` PNGs, opaque RGB without rounded corners.
- **Android:** `mipmap-anydpi-v26/ic_launcher.xml` = background color `ic_launcher_background` + vector drawables
  `ic_launcher_foreground` and `ic_launcher_monochrome` (themed icons, Android 13+). They mirror the two SVGs by
  hand: change both together. `mipmap-*dpi/ic_launcher.png` is the legacy icon. The notification icon
  `ic_stat_message` is separate.

After changing the SVGs, render the PNGs in Docker (add `-v <dir>:/p -e PREVIEW_DIR=/p` for
512 px previews):
```bash
docker run --rm -v "$PWD":/c -w /c alpine:3.25 sh tool/gen_icons.sh
```

## Structure
```
native/                      Rust crate `messenger_signal`: thin FFI wrapper over libsignal (`libsignal-protocol`)
  src/api/signal.rs          FFI functions: key generation, PQXDH session, 1:1 encrypt/decrypt, sender keys, safety numbers
  src/store.rs               in-memory libsignal stores over one StoreSnapshot → StoreDelta
  src/error.rs               typed errors (SignalErrorKind) for Dart
rust_builder/                Flutter FFI plugin with Cargokit: builds `native/` into the Android/iOS app
flutter_rust_bridge.yaml     FRB codegen config (Rust API → lib/crypto/native)
assets/icon/                 app icon sources (SVG), rendered by tool/gen_icons.sh
tool/gen_icons.sh            app icon PNGs for iOS and legacy Android, run in Docker
lib/
  api/api_client.dart        HTTP + error envelope, token refresh (single-flight, persist before use)
  auth/auth_controller.dart  Riverpod Notifier: stages starting → signedOut → deviceSetup / deviceConflict → ready
  auth/passkeys.dart         WebAuthn JSON ↔ platform passkeys (package:passkeys), error mapping
  crypto/native/             generated FRB bindings (do not edit; checked in)
  crypto/device_keys.dart    identity key, signed prekey, 100 one-time EC + 100 Kyber-1024 prekeys, Kyber last resort
  crypto/signal_store.dart   Signal protocol store on SQLCipher; `unit()` commits crypto state with messages
  crypto/signal_errors.dart  typed exceptions for crypto-core errors
  crypto/prekey_maintainer.dart  replenishing one-time prekeys, rotating signed / last-resort prekeys
  storage/secure_store.dart  Keychain / Keystore: session tokens, device_id + device_secret, keys, DB key, install marker
  storage/install_guard.dart paired install_id check (keychain + Application Support) to wipe stale state on reinstall or backup restore
  storage/app_db.dart        SQLCipher database per account: keys, sessions, contacts, conversations, messages, outbox
  chat/models.dart           Contact, Conversation, ChatMessage, ChatSummary, MessageStatus, OutboxEntry
  chat/changes.dart          ChatChanges: which conversations / messages a committed write changed
  chat/chat_repository.dart  local data: contacts, conversations, messages (pages), outbox, inbox bookkeeping
  chat/messenger.dart        thin facade over the layers below, the API for the UI and providers
  chat/safety_code.dart      safety-number QR text, digit groups, scan results
  chat/transport/            outbox_sender (POST /v1/envelopes, retries), inbox_receiver (fetch, park, ACK), api_guard
  chat/session/              session_service: claim bundles, encrypt / decrypt in one SignalStore.unit
  chat/codec/                payload_codec: envelope version 2, text / read JSON payloads
  chat/domain/               contact_service, group_service, outgoing (the one send path), message_service, read_receipts, incoming
  chat/events.dart           WebSocket /v1/events with reconnect
  chat/push.dart             FCM/APNs push token registration and content-free inbox wakeup
  chat/lifecycle.dart        app lifecycle: catch up when back on screen, key timer, read-receipt rule
  util/work_loop.dart        one run at a time; a call during a run makes it run once more
  chat/chat_providers.dart   messenger per signed-in account; chat list, conversation, paged history (MessageHistory), group invites & members
  providers.dart             infrastructure providers (overridden with fakes in tests)
  l10n/                      en / ru strings
  ui/                        about (license, source link), welcome, signup, device setup / replace, chats, chat, contact + safety number, add contact (QR / share), create group, group invites, group info
```

## Auth flow
1. **Sign-up:** email → 6-digit code → display name → the system creates a passkey → session without a device.
   The phone remembers the mapping from the passkey's `userHandle` (`options.user.id`) to `user_id` so future
   sign-ins can pick the right per-account device binding.
2. **Device:** keys are generated once per account (`e2ee.keys.pending.<user_id>`) and kept as *pending* until
   `POST /v1/devices` succeeds, then activated as `e2ee.keys.active.<user_id>`. A retry with the same keys is
   safe on the server. `device_secret` is stored per account (`auth.device.<user_id>`) before anything else.
3. **Sign-in on the same phone:** after the passkey ceremony returns `response.userHandle`, the phone looks up
   its `user_id` (comparing decoded handle bytes) and sends that account's `device_id` and `device_secret` with
   `login/finish`, binding the session right away. An unknown handle sends no device credentials; another
   account's credentials are never sent.
4. **New phone:** `device_exists` shows a screen that explains the consequences. The user must confirm explicitly.
   Then `POST /v1/devices/replace` is called. If the server answers `fresh_auth_required`, the passkey is asked for
   again (without attaching any device credentials) and `user_id` is verified before installing the new session;
   picking a different account's passkey logs out the accidental session and shows `WrongAccountPasskeyException`.
5. **Sign-out and switching accounts:** only one account is open at a time, with no in-app switcher. Signing out
   leaves the account's device credentials, E2EE keys, encrypted database and attachments on the phone under its
   own `user_id`, so signing into another account and later back into the first opens immediately on the same
   device with the same keys and history. Authenticated requests of `Messenger`, `PrekeyMaintainer`, `PushManager`,
   `EventChannel` and `AttachmentService` are bound to their account so late background work from a previous
   account never uses another account's session or signs it out. Only account deletion (`AccountWiper`) or a full
   install reset (`reconcileInstall` / `resetInstall`) erases an account's local data.
   `refresh_reused`, `session_revoked` and the like send the user back to the welcome screen.
6. **Lost passkey (Б-32, Ф-37).** Sign-in is passkey-only and there is no account recovery. When sign-in finds
   no passkey, is cancelled or fails (`PasskeyFailure` other than an unsupported device or an unassociated domain,
   or the server's `passkey_invalid`), the welcome screen shows a short help: the passkey is
   in iCloud Keychain (iPhone) or Google Password Manager (Android), so sign in to the same Apple ID / Google
   account; a passkey from another device works through the system QR code; a lost passkey cannot be restored,
   but a new account can be created. Buttons: "Try again" and "Create account".
   Sign-up on an email that already has an account: `verify` answers `email_in_use: true`, and the signup shows a
   confirmation (the old account opens only with its passkey; contacts, groups and chats do not move; the old
   account stays with whoever has its passkey, without this email) with "Sign in with passkey" (back to the
   welcome screen, which starts the sign-in), "Create new account" (name step with the same registration token)
   and "Cancel". Only after "Create new account" does `createAccount` send `move_email: true` with the
   registration options (the server refuses a used email without it). On `register/finish` the server moves the
   email to the new account. If the old passkey is found later, the password manager will list two entries and
   the new one has the date in its name. If another new account took
   the email after the code was checked, `account_exists` sends the user back to the email step. `/v1/me` may
   return `email: null` for the old account; the app does not show the email anywhere.

## Layers
`Messenger` (`chat/messenger.dart`) wires the layers and keeps the old public API (`sendText(peer, …)`,
`markRead(peer)`, `fetchInbox`, `flushOutbox`, contacts and invites). Dependencies point down only:
```
UI / providers ──► Messenger (facade)
domain     ContactService · MessageService · ReadReceipts · IncomingProcessor
             └─► Outgoing: the one send path (target → encrypt → persist rows + outbox row in one unit)
session    SessionService: hasSession, claim (POST /v1/keys/claim), encrypt / decrypt over SignalStore.unit
codec      EnvelopeFormat (version 2: type byte + libsignal message), PayloadCodec (text, read; decode → Payload)
transport  OutboxSender (WorkLoop, back-off, 409 → Outgoing.onMismatchedDevices, 426 keeps the row queued),
           InboxReceiver (pages, dedup, key_change, parking other kinds, ACK), ApiGuard (terminal session errors)
storage    ChatRepository (+ ChatWriter for writes inside a unit), AppDb
```
- **One send path.** A text and a read receipt both go through `Outgoing.queue(contact, payload, persist:)`:
  it finds the target (session, or a claimed PQXDH bundle of the contact's current device; otherwise `blocked`
  or `noPqKeys`), encrypts, and in the same `SignalStore.unit` transaction runs the caller's `persist` (the
  message row of a text, the read marks of a receipt) and writes the outbox row. Callers only decide what a
  held result means (a text is stored with that status, a receipt marks read locally).
- **Atomicity kept.** Protocol state, message rows, read marks, the outbox row and the dedup mark of an incoming
  envelope commit together; `ChatChanges` collected in the unit are published only after it commits.
- **Incoming.** `InboxReceiver` handles paging, dedup by envelope id, parking non-direct kinds and ACK;
  `IncomingProcessor` opens a direct envelope (`EnvelopeFormat`, `SessionService.decrypt` with
  `PayloadCodec.decode`) and dispatches the `Payload` (text / read / ignored / hidden / unsupported) to the
  domain services. Inbox record kinds are dispatched in `InboxReceiver`: `direct` → `IncomingProcessor`,
  `key_change` (a contact replaced their device, Б-18) → `ContactService.refresh` (once per contact and page,
  then ACKed), anything else is parked.

## Conversations, order, paging, updates
- **Conversations** (`conversations`): `id`, `kind` (`direct` or `group`),
  `peer_user_id` (direct), `group_id` (group), `last_message_id`, `last_activity` (device time of the last message written),
  `unread_count`, and `muted_until` / `pinned_at` (no UI yet). A direct conversation's id is
  `direct:<peer_user_id>` and a group conversation's id is `group:<group_id>` (deterministic, so creating either is idempotent).
  `last_message_id` and `unread_count` are recomputed by the repository in the same transaction as each message
  write. `messages.conversation_id` links a message to its conversation, `sender_user_id` is the author
  (NULL for this account). The UI opens a chat by conversation id (`ChatScreen(conversationId:)`,
  `ChatScreen.direct(peer)`).
- **Order:** `messages.seq INTEGER PRIMARY KEY AUTOINCREMENT` is the local order: assigned when a message is first
  written on this device, monotonic, never reused. History and "latest message" use it; `sent_at` (the sender's
  clock) is only displayed. Resending a held message updates it in place and keeps its `seq`. The chat list is
  ordered by pinned, then the latest message's `seq`, then title.
- **Paging:** `ChatRepository.messages(conversationId, beforeSeq:, limit:)` (newest first, cursor = `seq`).
  `messagesProvider(conversationId)` is a `MessageHistory` notifier: the first page (50) on open, `loadMore()`
  when the chat is scrolled near its top.
- **Targeted updates:** every committed write publishes a `ChatChanges` (changed conversation ids, changed message
  ids per conversation, `list` when a chat was added, `settings`). The chat list reloads fully only on `list`,
  otherwise re-reads just the changed rows (`chatsByIds`) and re-sorts; a chat's header
  (`conversationProvider`) reloads only for its id; `MessageHistory` re-reads only its changed message ids and
  merges them in place (a change to a message older than the loaded pages waits until that page is loaded).
  Bursts of changes during a query are merged into one reload. A status change of a chat's latest message
  (a receipt, a send result, a held message queued again) also marks its conversation (the list row shows that
  message). If the first full load of a provider fails, the error reaches the provider and the next change loads
  again from scratch; changes are not buffered while nothing is loaded (`watchChanges`). `conversationProvider` and `messagesProvider`
  are `autoDispose`: a closed chat drops its pages and listener. The chat list is one query (conversations ⨝
  contacts ⨝ latest message), no per-chat lookups.
- **Local schema:** version 1 of the SQLCipher schema in `storage/app_db.dart` is frozen (guarded by a reference
  snapshot in `test/app_db_schema_test.dart`). Every schema change must bump `AppDb.version`, add a migration step in
  `AppDb.migrations` (fresh databases also start from v1 and run all steps so fresh and upgraded schemas match), and
  add a test migrating a populated database from the previous version. Migrations run inside sqflite's open
  transaction together with `PRAGMA user_version`: a failed step rolls back and throws `DbMigrationFailed`, while a
  database newer than the app throws `UnsupportedDbVersion`; neither modifies or deletes the database file or key.
  The secure-storage format (`storage/secure_store.dart`) is subject to the same rule: do not change existing keys or
  value formats without keeping support for reading the previous format.

## Chat
- **Contacts:** one shows an invite (`msgr:<token>`, QR or share), the other scans or pastes it.
  The first identity key the server reports for a contact is trusted. If it changes (contact moved to a new phone),
  sending is held (`blocked`) and messages under the new key are kept unopened until the user confirms the new key
  in the chat, compares safety numbers, or rejects it (see **Safety numbers** and **Kept envelopes** below). A device change reaches the client
  durably as an inbox entry `kind: "key_change"` (also when the client was offline) and, while online, as the
  `identity_changed` signal; both re-read the contact (`GET /v1/contacts/{id}`) and only then is the entry ACKed.
  The warning is the state "current key ≠ verified key", so a repeated entry after a lost ACK does not warn twice.
  The same warning appears when `/v1/contacts` reports a new key for the *same* device (the session is not touched
  until the user confirms; messages of the trusted session still open) and when a former group member becomes a
  contact with a key other than the one accepted for their device on first use (the device is kept, the earlier
  key stays the verified one).
- **Device conflicts:** a device the server reports for a contact that this phone has recorded for another person
  (`device_owners`, `contact_devices`, `group_member_devices`, another contact) is never taken over silently. It is
  stored as the contact's `conflict_device_id` / `conflict_identity_key`, the contact keeps their previous device,
  the chat shows a "device conflict" banner (and the chat list a warning icon), and sending is held (`blocked`).
  Re-reading the contact, retries and "send again" do not change this, and neither does the server no longer
  reporting a device. If the contact has a trusted key, the conflict ends only when the server reports a device
  that is not recorded for someone else (then the usual key check applies: the trusted device and key, or "key
  changed"). A contact without a trusted key (first seen with a conflicting device) trusts no later device on
  first use: it becomes the pending device in the same banner. The banner says which case it is
  (`contacts.conflict_kind`): "recorded as another person's" when the device is on record for someone else
  (`deviceBelongsToOtherUser`, `other_user`), "one more device, none of their keys verified yet" when a contact
  without a trusted key reports another device (`unverified`), "messages came from another device under the key you
  trust" for kept envelopes from another device under the trusted key (`same_key`, see **Kept envelopes**); the
  chat list shows a matching icon, and the "Trust device" dialog does not claim another owner for the last two. The user can reject it ("Don't trust", below) or
  move it, with "Trust device" and a second confirmation in a
  dialog (`ChatRepository.confirmKey` through `Messenger.confirmKeyChange`): its owner record moves to the contact,
  history and group device rows of other people and sender keys recorded for it under other people are removed,
  another contact using it loses it (their chat holds messages until the server reports a device for them again),
  this account's sender key is rotated in every group where the device was listed under someone else or got that
  key, and in the groups of the people it was recorded for (`my_distribution_id` cleared, `group_skdm_sent` emptied, so the next group message redistributes a new
  one), and a stale protocol identity of the device and its session are dropped — all in one transaction — then held
  messages go out in order. This closes the case where a server that first assigned a contact's real device to
  someone else blocked that contact forever.
- **What a confirmation confirms:** "Confirm new key", "Trust device", "Mark as verified", a scanned safety number
  and "Don't trust" all pass the contact as shown to the user (`confirmKeyChange` / `verifyContact` /
  `verifyScanned` / `rejectKeyChange(peer, seen:)`); if the stored device, key, conflict or rejection changed in the
  meantime (`Contact.sameTrustState`, e.g. the server reported something else while the dialog or the safety-number
  screen was open), nothing changes and the user is told to check again (the screen then shows the new state). The
  stale identity of a confirmed key is dropped in the same transaction as the confirmation.
- **Identity keys in the protocol (Ф-18):** a key the server reports for a contact never becomes trusted without the
  user, neither for receiving nor for sending. libsignal trusts a remote key only if it equals the key stored for
  that device (`identities`) or, before the first session, the key the user trusts (`contacts.verified_key`: the first
  one seen, or one they confirmed), never the server's current key (`contacts.identity_key`). (Non-contact group
  members are still trusted on first use from `/state`, see **Groups**.) Anything else is `UntrustedIdentity`: a
  bundle is not used for sending, and an incoming PreKey message is not opened and creates no session; it is kept
  (**Kept envelopes**) and the presented key becomes the contact's current key, so the chat shows "key changed" and
  sending is held until the user decides. On the contact's current device a message is accepted only if the
  session's stored key is the trusted one; a session on any other key (accepted before this rule, or left by a crash)
  is treated the same way: its messages are kept, "key changed" shows the stored key, and nothing is sent
  over it (texts, receipts, group invites, sender key distribution all go through `markUntrustedStoredKey`).
  Re-reading the contact keeps such a stored key as the current key (the warning stays, whatever the server reports
  later); a third key reported for the device is shown as is. Confirming a key drops a stored identity other than
  it, with its session; "Don't trust" drops a stored identity other than the trusted key, with its session.
- **Safety numbers:** the contact screen (app bar of a direct chat) shows the name, "Verified" / "Not verified" and
  "Safety number". The safety number is libsignal's `Fingerprint` (version 2, 5200 iterations, as in Signal) over this
  account's and the contact's user ids (the 16 bytes of the UUIDs) and identity keys: 60 digits in groups of 5, the
  same on both phones, and a QR code (`msgr-sn:` + base64 of the scannable bytes). The identity key belongs to the
  device (one device per account in the pilot), so **the number changes when the contact moves to a new phone** (or
  this account does). The code is always computed for one key: the pending one when there is a key change, a device
  conflict or a rejected key (the screen says so), else the trusted one. "Scan contact's code" compares the scanned
  bytes with libsignal (`ScannableFingerprint::compare`): a match confirms exactly the key shown and marks it
  verified in one transaction; a mismatch shows a warning and changes nothing; a code of another version or not a
  safety number changes nothing. "Mark as verified" (after comparing the digits aloud or in person, with a second
  confirmation) does the same as a match. `contacts.verified_at` is the mark; the database clears it in the same
  transaction whenever `verified_key` changes (a confirmed key change, a moved device, ...), so a new key is never
  shown as verified. While a key change waits, the mark stays, and the banner says "the key you verified has
  changed".
- **"Don't trust" (rejecting a key):** in the "key changed" / "device conflict" banner and on the safety-number
  screen, with a second confirmation and the `seen` check, in one transaction: the current key goes back to the
  trusted one (and the contact's device to the one recorded with it in `contact_devices`; with a device conflict
  the previous device simply stays); a stored identity other than the trusted key is dropped with its session;
  envelopes kept under the rejected device and key become undecryptable in their places (any kept under another
  pair are the next question, see **Kept envelopes**); the rejected device and key are remembered
  (`rejected_device_id` / `rejected_key`) until the user verifies them or rejects another key. The server
  reporting them (`rejected_held` = 1) or a message under them asks nothing and keeps no envelope; the chat shows "You rejected the new key: messages are not sent until the key matches the verified
  one or you verify the new one", and sending stays `blocked`. When the server reports the trusted key again, the
  rejection ends and held messages are queued like after a confirmation (the contact is re-read right after
  "Don't trust", so a stale stored key, e.g. left by a crash, is left at once and the next message uses a
  fresh bundle for the trusted key); the rejected key stays remembered, so a server that keeps reporting the
  trusted key while the device presents the rejected one cannot ask about it again. A third key asks the usual question. The rejected key can still be verified
  later on the safety-number screen (that confirms it). A contact without a trusted key whose device was rejected
  trusts no later device on first use either.
- **Kept envelopes (`deferred_envelopes`):** an envelope from the contact's current device under a key the user
  neither trusts nor rejected (a PreKey message presenting it, or a message over a session on it), and a PreKey
  message from the device of a pending conflict under that device's key, is not opened. The whole inbox record
  (ciphertext, sender, device, server metadata) is stored with the key, in the same transaction as the "key
  changed" mark and the dedup mark, and then ACKed. A hidden placeholder message (status `deferred`, never shown
  or counted, with a random local id: the sender picks the ids of their own messages, so an id derived from the
  envelope could be taken in advance; a redelivery is recognized by its `deferred_envelopes` row) holds its place
  in the local order (`seq`); the chat shows one line "N messages under a new key — compare and confirm the key to
  read them". After the user confirms the key (or verifies it), the kept envelopes from that device under that key
  are opened in order through the normal receive path, and each result takes its placeholder's `seq` (a receipt or
  SKDM just removes it; SKDMs are processed then, so a contact's SKDM under an unconfirmed key is never accepted
  silently); envelopes under a confirmed key open even if a newer key for the same device is pending by then. If the user confirmed or
  rejected the key between the decision to keep an envelope and its transaction, it is opened or given up right
  after, in the same inbox run.
  - **Only the user ends a question with kept envelopes.** While envelopes are kept under a device and key that
    the trusted state does not open (and that the user did not reject), the contact shows that pair as pending:
    no report of the server ends it, whether it reports the old device and key again, another device, or clears
    a conflict (`ChatRepository.holdKeptQuestion` runs after every report and every decision). The pair is shown
    as a changed key of the contact (the device becomes the contact's current one until the user decides; "Don't
    trust" goes back to the device recorded with the trusted key), or as a device conflict when the device is on
    record for someone else, the contact has no trusted key, or it is another device under the trusted key (its own
    banner: "messages came from another device under the key you trust"; `conflict_kind` = `same_key`). With several
    such pairs the one with the earliest kept envelope is asked about; the others are asked about one by one after
    each decision. A pending question with kept envelopes is not replaced by another key or device, neither one the
    contact's device presents (`markKeyMismatch`: kept, it waits its turn) nor one the server reports
    (`upsertContact`), so confirming a later key can never drop the pending key's session before its envelopes are
    decided. A key the server reported meanwhile is asked about with its next report; a non-PreKey message under a
    third key meanwhile is undecryptable and asks again with its next message. "Don't trust" makes
    the envelopes under the rejected pair undecryptable in their places; so does the contact going away.
  - **Maximum age 30 days** (`SignalStore.keptEnvelopeMaxAge`), counted from the local time of receipt
    (`deferred_envelopes.created_at`), not the server's `accepted_at`: the server could otherwise date an envelope
    in the future and keep it (and the prekeys it names) longer. Older kept envelopes become undecryptable at the
    start of the next inbox fetch, whatever is pending.
  - **Prekeys:** a kept PreKey message records the signed, Kyber and one-time prekey ids it names (parsed, not yet
    authenticated). Retired signed / Kyber prekeys are deleted as usual except those named by a kept envelope
    younger than the maximum age **and** retired less than the maximum age before the usual deletion time (a
    genuine kept envelope names a prekey that was current when it was sent). So junk PreKey messages cannot keep
    every old prekey, nor keep one chosen old prekey forever by naming it again and again: any prekey is deleted at
    most 30 days after it would have been anyway. A kept envelope naming a deleted prekey is undecryptable when
    opened.

  This also runs at the start of every inbox fetch (after a crash between confirming and opening). At most **500**
  envelopes are kept per contact
  (`ChatRepository.maxDeferredPerContact`); beyond that they are recorded as undecryptable at once.
- **Send:** the message is encrypted and written to the outbox in one transaction with the Signal session state.
  If a new session cannot be started because the device is offline or the server is transiently busy while claiming
  keys (`POST /v1/keys/claim`), the message is still stored in `messages` (SQLCipher) in status `pending` **without**
  an `outbox` row (deferred encryption). `OutboxSender._flush` sends already-encrypted `outbox` rows first, then
  runs its `beforeFlush` hook (`Messenger._preparePending`), and if new rows were encrypted, sends them in a second
  pass. Thus claiming keys never delays already-ready envelopes, and a single broken conversation is isolated per
  peer/group. On `rate_limited`, claim retries back off per peer/group.
  The outbox is retried with the same `client_message_id` and ciphertext; `mismatched_devices` (the contact's
  device set changed, e.g. a new phone) re-reads the contact, then takes every direct envelope still queued for
  them out of the outbox in one transaction, in order: texts are held (see below), read receipts are dropped,
  SKDMs are re-sent later.
- **Held and deferred messages** are stored in `messages` without an `outbox` row. The status says why and how they
  leave:
  - `pending` (no `outbox` row): waiting for an attachment upload (while offline or on PUT idle timeout), or for key
    claim / session / group SKDM distribution while offline or on a transient server error (`NetworkException`, 5xx,
    `rate_limited`). Prepared automatically by `beforeFlush` on start, reconnect, `resumed`, outbox retry, or the next
    send in the same chat, with all trust checks in full force.
  - `blocked`: the user must act — the contact's key changed or a device conflicts. Sent only after the user
    confirms in the chat (banner); never by a retry. If a `blocked` message has nothing left to confirm (e.g. the
    server reported the old key again), it shows "Send again".
  - `unreachable`: no usable device and no key change (no device known, `POST /v1/keys/claim` returned none, the
    claim and the re-read contact still disagree, or `mismatched_devices` without a key change). Queued again
    automatically after the contact is re-read — on the next message to them, on start / reconnect (`catchUp`),
    back on screen and after new incoming messages (`Messenger.retryHeld`: a contact without a known device is
    re-read, otherwise its keys are claimed again) — and with "Send again" on the message.
  - `noPqKeys`: see below; retried with the next message and with "Send again".

  Order: unqueued messages of a chat (held, unencrypted `pending`, and `uploading` attachments) are always queued in
  strict `seq` order before any new message; the run stops at the first one that stays held, is still uploading, or
  waits for network / a transient claim error, and a new message (text or faster-uploading attachment) waits behind it
  (`pending` behind an offline/uploading message, or the held status behind a held one). A single `failed` or cancelled
  message never blocks or fails subsequent messages. All re-queueing runs one at a time (`MessageService` for 1:1;
  per-group in `GroupService`, with `beforeFlush` preparing at most 4 conversations concurrently and launching
  unuploaded attachments in the background outside both `beforeFlush` and the send lock, then kicking the outbox on
  completion — so a slow upload in one chat never blocks other chats, new sends, or already-ready outbox rows) and
  reads the contact in turn, so a message is never encrypted twice and a warning that appeared meanwhile still holds
  `blocked` messages. After `mismatched_devices` the outbox sender reads the outbox again instead of sending the rest of its
  snapshot. For groups, offline-queued messages defer SKDM distribution (`ensureSenderKeyDistributed`) until send
  time, so the group receives the message with the **membership at send time** rather than compose time (a member
  added before send receives it; a removed member does not — matching `stale_group_version` re-encryption).
  Offline (or a busy server) while queueing a held message again, that message becomes `unreachable`, so it is
  retried automatically — also a `blocked` one the user has just confirmed. A group message refused with
  `mismatched_devices` is marked failed (it does not stay "sending").
  Envelopes are sent with `version: 2`. A new session needs the contact's Kyber prekey (`pq_prekey` from
  `POST /v1/keys/claim`); without it the message is not encrypted and stays in status `noPqKeys`
  ("not sent", explained in the chat) and is retried, in order, with the next message to that contact.
- **Devices of a contact:** the server API is multi-device (`/v1/keys/claim` returns a bundle per device,
  `POST /v1/envelopes` takes a ciphertext per device, contacts list `devices`). The client still keeps one device
  per contact — the first in the server's list — and sends a list of one copy. Full multi-device support is Ф-27.
- **Receive:** WebSocket `inbox` signal or app start → fetch → decrypt → store → ACK.
  Duplicates are dropped by envelope id; a protocol/decryption error (a typed crypto-core error from the
  decrypt stage, a bad format, or an envelope version other than 2) is shown as undecryptable and ACKed,
  while storage/database errors and any error while storing the result abort without ACK so the envelope is redelivered.
  `Internal` (unreadable stored protocol state, a panic in the core) and `AddressMismatch` (a bug in the
  snapshot) are faults of this device, not of the message: the envelope is also shown as undecryptable and
  ACKed, and in the same transaction the original envelope from `/v1/inbox` is kept in `pending_envelopes`
  with `kind: "direct_failed"` and `raw_json = {"error": "internal" | "address_mismatch", "error_message": …,
  "envelope": {…}}`, so a fixed build can decrypt it later (no automatic retry yet). The failed decrypt
  changes no protocol state. The other protocol errors (`InvalidMessage`, `DuplicateMessage`, `InvalidKeyId`,
  `SessionNotFound`, `UntrustedIdentity`) keep nothing.
  A message from a contact's current device under a key other than the trusted one is kept (see **Kept
  envelopes**); one under a key the user rejected is undecryptable. A message from a previous device of the contact
  (`contact_devices`) with another key than recorded is undecryptable with a notice in the chat ("unexpected
  security key"; at most one per device and day). The current device accepts only the key the user trusts
  (`verified_key`).
  `key_change` entries are handled as described under **Contacts** and are not parked.
  Non-direct envelopes of unknown future kinds are parked in `pending_envelopes` and ACKed.
  `group_event` and `group_message` envelopes are processed directly (and any parked `group_*` entries in
  `pending_envelopes` are drained on the next `fetchInbox`).
  For forward compatibility, decrypted payloads with an unknown `type` or unsupported `v`:
  - `type == "read"` with unsupported `v` is ignored (service message, no bubble);
  - any unknown/unsupported payload with `"hidden": true` is saved in `pending_envelopes` (`kind: "direct_hidden"`)
    and hidden from chats and chat previews;
  - all other unknown/unsupported payloads are saved with status `unsupported` and raw JSON in `body`.
- **When the client syncs** (`messengerProvider`, `chat/lifecycle.dart`):
  - *start / sign-in and every WebSocket (re)connect* (`catchUp`): push token, prekey check, contacts, inbox, outbox;
  - *WebSocket `inbox` signal or push*: inbox;
  - *back on screen* (`AppLifecycleState.resumed` after any other state, `ForegroundSync`): inbox, outbox,
    prekey check; if the socket is known to be down it reconnects at once (`EventChannel.reconnectNow`, back-off
    reset) instead of waiting for its timer, and the new connection's `catchUp` does the rest. Coming back from
    `inactive` only (a system dialog, Control Center: the app stayed visible) just restarts the key timer;
  - *on screen*: a prekey check every `PrekeyPolicy.checkEvery` (**6 h**); the timer stops when the app leaves the
    screen (inactive, hidden, paused) and on sign-out;
  - *off screen*: nothing new is started; work in progress finishes; the socket is not closed (background
    behaviour is Ф-23).
  `flushOutbox`, `fetchInbox`, `markRead` (per contact) and push registration run one at a time, and a call during
  a run makes it run once more (`WorkLoop`): a message queued or an inbox signal received while a run is busy is
  handled without another event; several calls during one run give one extra pass. `fetchInbox` returns the
  number of new messages over all passes of the run. An error ends the run and reaches everyone waiting on it;
  the outbox retries on its back-off timer, the rest on the next event.
- **Read receipts:** messages are marked read (and a receipt is sent) only while the user can see them:
  the app is `resumed` and the chat's route is the top one (`ModalRoute.isCurrent`; a dialog over the chat
  counts as not on top). The rule is `shouldMarkRead` in `chat/lifecycle.dart`; the chat screen checks it on every
  build, and it rebuilds on new messages, on lifecycle changes and when a route above it closes, so messages that
  arrived while the app was in the background are marked when it comes back with the chat open.
- **Storage:** SQLCipher database (`messenger_<user_id>.db`), attachments and secure-storage entries are kept
  separately per `user_id` (`db.key.<user_id>`, `auth.device.<user_id>`, `e2ee.keys.active.<user_id>`,
  `e2ee.keys.pending.<user_id>`, `pref.read_receipts.<user_id>`), plus a shared passkey handle index
  (`auth.passkey_handles`) and active-session state (`auth.session`, `auth.pending_deletion`, `install.id`).
  Legacy shared keys (`auth.device`, `e2ee.keys.active`, `e2ee.keys.pending`) from earlier pre-release builds are
  removed best-effort on launch. Chat history stays on the phone; a new phone starts empty. A paired random
  `install_id` in secure storage and `Application Support` resets both on reinstall or backup restore (updating
  from an earlier pre-release build without the marker wipes local state once; no migration before the first
  release). If startup reconciliation throws (e.g. locked Keychain or broken Android Keystore), nothing is erased
  automatically: `StartupErrorApp` shows a recovery screen that auto-retries on `AppLifecycleState.resumed`, and
  on Android offers a user-confirmed local data reset (`resetInstall`) after 3 failed retries.
- **Push notifications:** Content-free "New message" notifications (FCM on Android, APNs on iOS) are sent for
  non-silent direct messages, group messages, group invites, and a new member's other devices when they join. Silent envelopes
  (such as read receipts) and group membership events (`group_event`) do not trigger push notifications.
  - **Android (FCM):** implemented via `firebase_core` + `firebase_messaging` (`FcmPushGateway` in `lib/chat/push.dart`,
    config in `android/app/google-services.json`, `com.google.gms.google-services` Gradle plugin). `Firebase.initializeApp()`
    runs only on Android (`Platform.isAndroid`), and FCM auto-initialization is disabled in the manifest
    (`firebase_messaging_auto_init_enabled=false`) and enabled at the first sign-in, so a fresh install does not contact
    Google before sign-in (it stays enabled after sign-out).
    The `messages` notification channel (localized en/ru) is created natively in `MainActivity.onCreate` and referenced by
    `com.google.firebase.messaging.default_notification_channel_id` and the backend FCM payload
    (`android.notification.channel_id`), with monochrome status icon `ic_stat_message`. On Android 13+,
    `POST_NOTIFICATIONS` is requested once per installation after sign-in (persisted in secure storage, not reset on
    sign-out); denying it does not break messaging, and Settings shows a notice while notifications are turned off. While
    the app is in the foreground, incoming pushes only wake inbox sync (`onInboxSignal`) without showing a duplicate system
    notification; when backgrounded or terminated, Android displays the notification from the FCM payload directly (no
    background Dart isolate handler is registered) and tapping it wakes inbox sync (`onMessageOpenedApp` /
    `getInitialMessage`).
  - **Testing Android push on a device:** requires Google Play Services (a physical Android phone or an Android Emulator with
    a Google APIs / Google Play image) and a backend running with `PUSH_DRIVER=live` and FCM credentials.
  - **iOS (APNs):** `PlatformPushGateway` uses `app.twotins.messenger/push` for token registration and notification
    permissions. `AppDelegate` handles foreground notifications and taps, waking inbox sync without a foreground banner.
    Firebase is not initialized on iOS; development-signed Xcode builds use the APNs sandbox.

## Groups (sender keys, Ф-11 + Ф-12)
- **Local model:** `contact_devices` (positive history of `(user_id, device_id, identity_key)` seen for
  contacts, so delayed 1:1 messages from a contact's previous phone are accepted only if both the pair is in history and
  `identities` matches its recorded key), `groups` (local name, `name_version`, membership `version`, `owner_id`, `closed`,
  `my_role`, `my_joined_version`, `state_cursor`, `my_distribution_id`), `group_members`, `group_member_devices`,
  `group_owner_history`, `group_invites`, `group_remote_sender_keys`, `group_skdm_sent`, and `group_pending_messages`.
  `outbox` supports both direct rows (`peer`/`device_id`) and group rows (`group_id`/`group_version`, NULL `peer`/`device_id`).
  `messages.undelivered_count` records `undelivered_user_ids.length` from the server.
- **Membership & invites:** membership is built from ordered inbox `group_event` records plus catch-up via
  `GET /v1/groups/{id}/state` whenever versions diverge, on `add` / `member_device_changed`, or after `stale_group_version`.
  Group names are never stored on the server: on invite, the owner encrypts a `group_invite` payload (`{"v":1,"type":"group_invite","group_id":…,"name":…}`)
  through the existing 1:1 Signal session (state committed in `SignalStore.unit`) and puts the ciphertext in the invite's
  `payload`. The invitee decrypts `payload` once when first syncing `GET /v1/group-invites` and stores the decrypted name
  in `group_invites` in the same transaction as the 1:1 ratchet state. A local system notice ("You joined the group")
  marks the start of the member's visible history.
- **Renaming:** an E2EE group message of type `rename` (`{"v":1,"type":"rename","id":…,"name":…,"ts":…}`), accepted only
  if `sender_user_id` matches the group owner at `group_version` AND `group_version` is at least the version of the most
  recent ownership change (tracked in `group_owner_history`).
- **Sender keys & SKDM:** each device maintains one `my_distribution_id` (UUIDv4) per group. Before sending,
  `GroupService.ensureSenderKeyDistributed` creates the sender key if missing and queues an `skdm` payload
  (`{"v":1,"type":"skdm","group_id":…,"distribution_id":…,"skdm":<b64>}`) as a `silent: true` 1:1 envelope through
  `Outgoing.queueForDevices` to every verified active device returned by `POST /v1/keys/claim` for each member not yet in
  `group_skdm_sent` (including non-contacts). For existing contacts, the claimed device and key must match `contacts`
  (otherwise the contact is refreshed, a key-change warning is shown and SKDM is not sent); for non-contacts, claimed
  devices and keys must match `group_member_devices` from `/state` (never overwritten from the same `keys/claim` response).
  If an SKDM outbox entry fails or hits `mismatched_devices`, its `group_skdm_sent` rows are cleared so it is re-sent.
  Incoming `skdm` payloads are accepted only from a current member of that group and a device in `group_member_devices`,
  processed via `processSenderKeyDistribution` and recorded with `(group_id, sender_user_id, sender_device_id, distribution_id)`
  in the same `SignalStore.unit` transaction as the 1:1 decrypt.
- **Rotation & atomic encryption:** after any `remove` or `leave` (whether of another member or of this account), `close`,
  or re-joining a group, `my_distribution_id` is cleared and `group_skdm_sent` is wiped, forcing a fresh `distribution_id`
  and new SKDM distribution before the next send. Inside the encryption `SignalStore.unit`, `groups.my_distribution_id`
  and `groups.version` are re-checked against what was distributed; if a concurrent membership event invalidated the key,
  the unit rolls back and retries with a freshly distributed key.
- **Sending & `stale_group_version`:** `encryptGroup` runs once per message, then `POST /v1/groups/{id}/messages` sends
  the ciphertext at `group_version`. On `409 stale_group_version`, `OutboxSender` invokes `GroupService.onStaleGroupVersion`:
  syncs `/state`, rotates/distributes SKDM if needed, re-encrypts with a new UUIDv7 `client_message_id` (preserving the
  UI `message_id`), and retries (network errors schedule a retry; after 5 persistent stale attempts the entry is marked
  `failed` so it never blocks the rest of the outbox). Any `undelivered_user_ids` in the response are shown as
  "Not delivered to N members".
- **Deferred messages:** `group_message` envelopes are verified against current group membership and device ownership
  (`group_member_devices`) and decrypted only with sender keys recorded for that `(sender_user_id, sender_device_id)`.
  If a `group_message` arrives before the sender's SKDM (no known `distribution_id` or libsignal `AddressMismatch` against
  older distribution ids), it is stored in `group_pending_messages` (preserving arrival order via `seq`) and ACKed on the
  server. Once the matching `skdm` arrives — and also on every subsequent `fetchInbox` pass — deferred messages are
  drained in original order with per-message error isolation inside `SignalStore.unit` transactions.
- **Non-contact member names & key trust:** member display names come from the server's `Group.members[].display_name`
  (stored in `group_members`, falling back to `contacts.display_name` or a localized "Member" label). For non-contact
  group members, the first identity key reported for a device from `/state` (`group_member_devices`) is trusted (TOFU)
  in `SignalStore._snapshot` before the first session (never used for users present in `contacts`); once libsignal saves
  the key in `identities`, a different key on the same device id is rejected.
  A device the snapshot lists for two people, that is recorded for someone else, or whose key differs from the stored
  one is refused and counted in `group_members.rejected_devices`: the group screen marks the member ("device could
  not be verified: does not receive your messages"), no SKDM goes to them, and sending does not re-read `/state`
  for them every time (the next snapshot recounts). Device replacement gives a new `device_id`
  and arrives via `member_device_changed`, triggering `/state` sync and SKDM delivery to the new device. Safety numbers
  exist only for contacts (a 1:1 chat); a non-contact member's key cannot be compared yet.

## Attachments (Ф-09 + Ф-10)
- **Streaming encryption (Rust, `native/src/api/attachment.rs`):** files are encrypted and decrypted
  streamingly (file → file) with 64 KiB chunks so a 100 MiB video never loads into RAM.
  - **Cipher:** `XChaCha20-Poly1305` (`chacha20poly1305 = "=0.10.1"`) with a fresh random 32-byte key
    per attachment (never reused) and a 24-byte STREAM nonce (`nonce_prefix (19 B) || chunk_index_be (4 B) || final_flag (1 B)`).
    Reordering, dropping, truncating, or appending chunks fails AEAD authentication.
  - **Header (28 B, also AAD for every chunk):** magic `MSGA`, format version `1`, chunk size `u32` BE (`65536`),
    and 19-byte random `nonce_prefix`.
  - **Integrity digest:** SHA-256 of the complete ciphertext is carried inside the E2EE descriptor (`digest`)
    and verified in constant time **before** decrypting any chunk.
- **Size padding (Padmé):** plaintext is zero-padded to a Padmé bucket (minimum 512 B) before encryption so
  the server only sees the bucketed ciphertext size. The 100 MiB server limit is checked **after** padding
  and before starting upload.
- **Image metadata stripping:**
  - JPEG images of any size are streamed segment-by-segment in Rust (`stream_strip_jpeg`, O(64 KiB) RAM),
    removing APP1 (EXIF/GPS/XMP), APP3–APP13, APP15, and COM while preserving a minimal 26-byte EXIF block
    containing **only** the `Orientation` tag (`0x0112`) so camera photos stay upright.
  - PNG and WebP images ≤ 30 MiB are stripped with `img-parts = "=0.4.0"` (preserving `Orientation`, clearing
    WebP `VP8X` XMP flag); PNG > 30 MiB is streamed (`stream_strip_png`); WebP > 30 MiB is rejected.
  - Gallery photo picking passes `imageQuality: 95, requestFullMetadata: false`, which transcodes iOS
    HEIC/HEIF photos to JPEG before Rust strips metadata. If the user selects an HEIC/HEIF/AVIF/TIFF file
    directly (e.g. via "File"), the UI warns that GPS/camera metadata cannot be stripped and asks for
    confirmation before sending.
  - Any temporary stripped plaintext file is created inside the ephemeral preview cache directory (never next
    to ciphertext) and deleted immediately on drop.
- **E2EE descriptor (`PayloadCodec`):** new payload types `file` (1:1) and `group_file` (groups) with
  optional `caption` and `att` (`id`, 32-byte `key`, 32-byte `digest`, `size`, `name`, `mime`, `kind`:
  `image | video | file`, optional `width`, `height`, `duration_ms`). Every field is validated on decode;
  invalid descriptors become `unsupported` without crashing. The envelope passes `attachment_ids: [att.id]`.
- **Encrypted local storage & plaintext lifetime (`AttachmentStorage`):**
  - Both sender and recipient store only ciphertext under random UUID filenames (`<uuid>.enc`) in
    `<appSupport>/attachments/<userId>/` (excluded from backups: iOS `NSURLIsExcludedFromBackupKey` via
    `app.messenger/storage` channel, Android `allowBackup="false"` and `data_extraction_rules.xml`).
    The database stores **only the relative filename** (never an absolute path), so iOS container UUID
    relocations on app updates never orphan or lose attachments.
  - Keys live only in SQLCipher (`attachments` table); Rust zeroizes key buffers on drop.
  - **Plaintext lifetime:**
    - Inline photo/video viewer (`AttachmentViewerScreen`): decrypted into `<cache>/attachment_preview/<userId>/`
      and deleted when the viewer closes (unless handed off to Share / Open-in). Images are checked via
      `ImageDescriptor` header inspection before decoding (rejecting decompression bombs > 50 MP or > 16384 px)
      and decoded with aspect-ratio-preserving `cacheWidth` and `cacheHeight` ≤ 2048 px.
    - External "Open in…" (`open_filex`) and "Save / Share" (`share_plus`): decrypted files remain in
      `<cache>/attachment_preview/<userId>/` until the next cold app start (or 24 h TTL) so external Android/iOS
      apps can read them asynchronously after `share()`/`open()` returns.
    - Temporary picker copies (`image_picker` / `file_picker`) inside cache/temp are deleted right after
      `prepareOutgoing` (`FilePicker.clearTemporaryFiles()` is also called).
  - Original filenames are never used as paths; `FilenameSanitizer` strips traversal/control/RLO/forbidden
    chars and truncates to **200 UTF-8 bytes** (preserving short extensions).
  - External opening (`AttachmentOpenPolicy`) derives the MIME type strictly from the sanitized filename's
    extension via a whitelist (never trusting `att.mime`) and blocks `.apk`, executables, `.html`/`.svg`,
    and scripts from "Open in…" (export/share only).
- **Upload & download states (`AttachmentService`):**
  - Upload state (`upload_id`, `upload_url`, `bytes_transferred`, `attachment_id`, `attachment_expires_at`)
    persists in SQLite across restarts. Expired URLs (403) refresh via `.../url`; `upload_expired` (410)
    reserves a new upload for the same ciphertext; lost `/complete` responses retry `/complete` with the
    same `upload_id`; 413/507 mark the message failed with a delete action; uploads can be cancelled.
  - **Offline uploads, PUT idle timeout & server errors:**
    - **No network (`NetworkException`, including PUT timeouts):** if the device is offline, the connection drops, or a
      storage PUT stalls (30 s idle timeout while streaming body bytes or draining the response body; `max(30 s, min(size, 2 MiB) / 10 KiB/s)`
      capped at 3 min while waiting for response headers after the body is handed to the OS send buffer), the PUT is
      aborted via `AbortableStreamedRequest` (closing the socket and file stream) and treated as `NetworkException`.
      The attachment stays in `MessageStatus.pending` (with `transfer_state` kept as `uploading` or `uploaded` +
      `complete_pending`, `error_code` set to `network` / `complete_pending` — never `failed`), shows no error snackbar,
      and displays "Waiting for network…" with a Cancel button. Offline attachments wait indefinitely (hours, overnight,
      days) and keep strict `seq` order relative to messages queued behind them. `beforeFlush` (on start, reconnect,
      `resumed`, or retry backoff) kicks off unuploaded attachments in the background without waiting inside
      `OutboxSender._flush`, reusing the persisted upload reservation (`upload_id`) and URL across retries and app
      restarts (re-sending the PUT body from byte 0 with `bytes_transferred` reset to 0); on completion it kicks the
      outbox to encrypt and send in strict `seq` order, and on a network error it schedules `OutboxSender` backoff retry.
    - **Protocol recovery inside one attempt:** expired presigned URLs (403 on PUT → refresh via `.../url`), expired
      upload slots (410 / `upload_expired` / `upload_not_found` → reserve a new upload), and a single automatic re-PUT
      on `upload_incomplete` are handled transparently within the same attempt.
    - **Server / storage errors → immediate `failed`:** any other error returned by the server or storage (5xx, 408,
      429, `internal`, `upload_failed`, `upload_incomplete` after the re-PUT, 413 `attachment_too_large`, 507
      `quota_exceeded`, other 4xx `storage_rejected`) or missing local ciphertext immediately marks the attachment and
      message `failed` (storing the error code in `error_code`), with no automatic retries. Non-terminal errors show
      manual "Send again" (`prepareForManualRetry`, which starts one new attempt — waiting for network if offline, or
      marking `failed` again if the server rejects it); 413/507/missing local file show only Delete. As a deliberate
      exception to strict `seq` order, when an attachment becomes `failed` on a server/storage error, subsequent
      messages in the chat proceed immediately (outbox is kicked) instead of waiting, and the user retries the
      attachment manually. Cancelling an offline or in-flight upload marks it `cancelled`/`failed`, deletes the local
      ciphertext, prevents automatic sending when online, and immediately unblocks any messages queued behind it.
  - Envelopes are encrypted **only after** `/complete`. If a held message waits past the 30-day retention
    window (with a 1-day safety margin), its prepared ciphertext is re-uploaded for a fresh `attachment_id`
    before encrypting the envelope. In groups, `stale_group_version` re-encrypts only the envelope without
    re-uploading the attachment.
  - Downloads support HTTP `Range` resume, refresh expired read URLs (403/410), mark `attachment_expired` /
    `attachment_not_found` permanently, report disk-space errors as retryable, and verify size + SHA-256 +
    AEAD before marking `downloaded` (any failure deletes the file and marks it `corrupted`).
- **Limitations:**
  - Video and document metadata is **not** stripped (only JPEG/PNG/WebP images have EXIF/XMP/IPTC/comments stripped).
  - Auto-download applies only to incoming images up to **10 MiB** (`AttachmentService.defaultAutoDownloadImageMaxBytes`);
    larger images, videos, and documents download on user tap.
  - One attachment per message.
  - **iOS verification checklist (Mac / Xcode):** verify `NSPhotoLibraryUsageDescription` and
    `NSPhotoLibraryAddUsageDescription` prompts in `Info.plist`, confirm `excludeFromBackup` sets
    `NSURLIsExcludedFromBackupKey` on `<appSupport>/attachments/<userId>/`, and test gallery photo/video
    picking, `video_player` playback, `open_filex`, and `share_plus` export on a device/simulator.

## Crypto core (libsignal)
- **What:** official [libsignal](https://github.com/signalapp/libsignal) (`libsignal-protocol`, tag `v0.109.3`)
  behind a thin Rust wrapper (`native/`) and [flutter_rust_bridge](https://cjycode.com/flutter_rust_bridge/) `2.13.0`.
  PQXDH with Kyber-1024 is mandatory (a bundle without a Kyber prekey is rejected); the SPQR post-quantum ratchet
  is on by default. Sender keys are in the wrapper for future groups but not used by the app yet.
- **Store model:** for each operation Dart reads the rows it needs (session and identity of one remote address,
  the prekeys a PreKey message names, used last-resort base keys) into a `StoreSnapshot`, calls Rust once,
  and writes the returned `StoreDelta` in the same SQLite transaction as its own rows. Each snapshot is bound to
  one `ProtocolAddress`; using it for another address fails with `AddressMismatch`.
  Addresses: `ProtocolAddress(name = device UUID from the server, device_id = 1)`.
- **Keys:** at registration Rust generates the identity key, signed prekey 1, one-time EC prekeys 1–100,
  one-time Kyber prekeys 1–100 and the Kyber last-resort prekey 101. The database `kv` table keeps the next free ids
  (`next_prekey_id`, `next_kyber_prekey_id`, `next_signed_prekey_id`) for replenishing. A last-resort Kyber prekey
  may be used once per (signed prekey, base key): replays are rejected (`kyber_used_base_keys`).
- **Replenishing and rotation (`PrekeyMaintainer`, Ф-13):** runs after start/sign-in and every reconnect
  (`catchUp`), when the app comes back on screen, every **6 hours** while it stays there (`checkEvery`), and after
  a fetch that decrypted a PreKey message — at most once per **minute** for that reason (`preKeyCheckInterval`,
  measured from the start of the last check of any kind; a PreKey message inside the window schedules one check
  at its end, dropped if another check starts first). Defaults (`PrekeyPolicy`, overridable through
  `prekeyPolicyProvider`):
  - `GET /v1/keys/count`: if either kind has fewer than **20** one-time prekeys, both kinds are topped up to **100**
    (never above the server's 500 per kind);
  - every **7 days** a new signed prekey and a new Kyber last-resort prekey (ids from `next_signed_prekey_id` /
    `next_kyber_prekey_id`; time of the last rotation in `kv.keys_rotated_at`);
  - replaced keys get `retired_at` once the server confirmed the new ones and are deleted **30 days** later
    (a retired last-resort prekey together with its `kyber_used_base_keys` rows), so PreKey messages built on a
    bundle claimed before the rotation still decrypt.

  Order, so the server never hands out a key whose private part is not stored here:
  1. generate (the one-time batches off the UI thread with `signalCallAsync`; the single signed and last-resort
     keys are cheap and generated inline), then in **one transaction** store the private records,
     advance the id counters and write the request body as `kv.pending_key_upload` (with a random `batch_id`);
  2. write the next ids and the new signed / last-resort prekeys (the previous ones kept as `previous_*`) to the
     active key material in secure storage, the import source if the database is lost;
  3. `POST /v1/keys/publish`; only after `200` clear the pending upload and retire replaced keys.

  A run first re-sends a pending upload (crash, no network, lost response) instead of generating new keys. The
  server ignores a repeated `batch_id` (applied last), so keys claimed between the lost response and the retry are
  not handed out again (nor deleted again). `prekey_limit` rejects the whole request, so none of its keys are on
  the server: the batch is trimmed to `500 − count` per kind (or the full limit when `replace_one_time: true`,
  since old keys will be deleted) and sent under a new `batch_id`; if it is rejected again (a lower server
  limit), the one-time keys are dropped and only a rotation (or an empty `replace_one_time: true` batch, which
  still deletes stale keys on the server) goes out; if even that is rejected, the batch is abandoned (its signed /
  last-resort keys retired, keeping any replacement mark) and the rotation is retried on the next run. Private
  records of dropped one-time keys are kept, because an earlier attempt that timed out on the phone may still be
  applied by the server; they are never re-sent, and the id counters do not go back. Network errors leave the batch
  pending for the next trigger; a terminal `401` signs out. A run never blocks sending or receiving; retired keys
  are cleaned up before anything else, so a stuck batch does not stop that.

  One run at a time: a call during a run sets a flag and the run repeats once it is done.
  Ids wrap like Signal's: after `0xFFFFFF` back to 1, skipping ids still in the local table (Kyber one-time and
  last-resort prekeys share one id space). A re-import (`SignalStore.open` with a new `device_id` or a lost
  database) continues from the next ids recorded in secure storage and imports the current and previous signed
  and last-resort prekeys, both not yet retired. If secure storage no longer holds the initial one-time prekeys or
  a publish has already occurred (`nextPrekeyId != null`), `SignalStore.open` also writes
  `kv.replace_one_time_prekeys` in the same transaction: the next `PrekeyMaintainer` run prepares a full target
  batch of both kinds together with a signed/last-resort rotation and publishes with `replace_one_time: true`,
  deleting all stale one-time prekeys on the server atomically so new peers decrypt on the first try. The mark is
  cleared only after a `200` response to a batch carrying `replace_one_time: true` (in the same transaction as
  clearing `pending_key_upload`), so restarts, network drops and server rejections never lose it. `dropActivePrekeys`
  is retried on every `SignalStore.open` so a crash right after the initial import does not leave one-time private
  keys in secure storage. Secure storage keeps only one previous key of each kind: after a re-import, a bundle
  claimed before the last-but-one rotation no longer decrypts.
- **Errors:** Rust returns a typed `SignalError` (`UntrustedIdentity`, `InvalidMessage`, `DuplicateMessage`,
  `InvalidKeyId`, `SessionNotFound`, `AddressMismatch`, `Internal`), mapped to `SignalProtocolException` subclasses.
- **Build:** Android: Cargokit (`rust_builder/`) runs cargo for each ABI during `flutter build apk`, with the app's NDK.
  Rust is pinned: `native/rust-toolchain.toml` (plain cargo) and `native/cargokit.yaml` (Cargokit, which runs
  `rustup run <toolchain>` and ignores the toolchain file) name the same version; `scripts/docker-check.sh`
  builds its image with it and fails if the two files disagree or `rustc -V` differs. To move to a new Rust,
  change both files and bump `RUST_IMAGE_REV`.
  `flutter test` runs on the host and loads `native/target/release/libmessenger_signal.so`
  (or `MESSENGER_SIGNAL_LIB`; see `test/flutter_test_config.dart`). After changing `native/src/api`, run
  `flutter_rust_bridge_codegen generate`; `scripts/docker-check.sh` fails on stale bindings.
  iOS needs macOS (FRB's `dart-sys` and `oslog` call `xcrun`), so it is built on a Mac as a separate task.
- **App version:** every request (and the WebSocket upgrade) sends `X-Client-Version` = `appVersion` from
  `lib/config.dart`, which must equal the `pubspec.yaml` version (a unit test checks it; bump both). When the server
  answers `426 client_update_required`, `updateRequiredProvider` flips and the app shows only an "update the app" screen.
- **Key types:** published keys carry `key_type` (`curve25519` / `kyber1024`) and the identity key
  `identity_key_type`; a claimed bundle whose identity, signed or Kyber prekey has another type starts no session
  (shown like a missing Kyber prekey). A one-time prekey of an unknown type is left out and the session starts
  without it (PQXDH does not need one), so retries do not waste claimed keys.

- **Review sample chats:** for app store review accounts (identified by the optional `review` field on
  `GET /v1/me`), the client populates the pre-provisioned direct chat and group with a local group title
  (`Test group`) and a few short sample messages once per local database. Ordinary accounts with named groups
  do not make an extra `/v1/me` request. Sample messages are created strictly on the device: they never enter
  the outbox and do not trigger read receipts or notifications. Their text reaches the server only if the
  user attaches a sample to an abuse report.

## Known gaps
- Restoring an older backup onto the same device is not caught by the paired `install_id` marker: keychain and files still match, so Signal ratchet state rolls back to the backup point.
- A socket the OS dropped silently in the background still looks open on resume, so `reconnectNow` keeps it;
  live events resume only when the ping (30 s) notices. The inbox is fetched on resume anyway.
- iOS: the Rust library is built by Cargokit on a Mac (`rust_builder/ios`); verified on Simulator (Debug), while Release builds and physical device runs are not verified yet.
- The identity, signed prekey and Kyber last-resort prekey also stay in secure storage as the import source for the
  database. Until the first chat start the pending/active copy there also holds the 200 one-time private keys
  (≈ 0.6 MB of JSON); they are dropped once the database has them.
- Group read receipts and multi-device accounts (Ф-27) are not implemented yet (though SKDM
  sending already supports multiple devices for non-contacts; for contacts only `contact.deviceId` is used until Ф-27).
- Group message membership checks use the current local membership: if `syncGroups` at startup runs ahead of `fetchInbox`,
  messages sent by a removed member before their removal are dropped.
- Mute and pin are columns only (no UI, nothing sets them).
- `last_activity` uses the device clock (not used for ordering). Unread counts cover received, undecryptable and
  unsupported incoming messages; read receipts name only received / unsupported ones.
- A contact with a second device (Ф-27) makes the server answer `mismatched_devices`; such messages are
  `unreachable` and each automatic retry re-encrypts and is refused again (before Ф-29 they stayed `blocked`).
- With a rejected key the contact is unreachable: nothing is sent until the server reports the trusted key again
  or the user verifies the rejected one. A contact who really moved to a new phone must be verified (safety number)
  before they can be reached again.
- Kept envelopes are opened only after the user confirms, within 30 days of receipt; prekeys lost with a lost
  database are gone, and those messages become undecryptable. The server (or anyone it relays for) can queue
  questions with junk PreKey messages under random keys for a contact: up to 500 kept envelopes, each pair asked
  about until the user rejects it or 30 days pass. The "N messages under a new key" line counts all kept
  envelopes of the contact, also those of pairs asked about later. If the server reports the old device again
  between a confirmed new device and the opening of its kept envelopes, those envelopes are asked about again. Envelopes beyond 500 per contact are
  undecryptable at once. A kept whisper message opens only if its session still exists when the user confirms.
- Safety numbers cover the contact's one device (pilot: one device per account, Ф-27); with several devices there
  will be one number per device pair or a per-account key. Non-contact group members have no safety number.
- The contact and safety-number screens and their QR scan have not been run on a device yet (the scanner is the
  same as for invites).
- Paging is backwards only: a chat opens at the newest message; there is no jump to the first unread message.
- No text message padding yet (attachments use Padmé padding).
