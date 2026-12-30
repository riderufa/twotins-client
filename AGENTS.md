# Agent guide

Flutter client of the E2EE messenger TwoTins. This repository is **public**: everything you commit, push or
write in a PR is visible to everyone. The server lives in a private repository; if you have access to it, its
`AGENTS.md` links to the project status and backlogs. Do not copy anything from there into this repository.

- **Never publish:** secrets, server addresses other than `twotins.app`, people's names or email addresses (except the copyright holder in the license notices), details of
  an unfixed vulnerability (prepare such a fix privately and ask the maintainer).
- **Overview:** [`README.md`](README.md). Building and publishing the source of a build: [`BUILDING.md`](BUILDING.md).
- **License:** AGPL-3.0-only with an app store permission ([`LICENSE-EXCEPTION.md`](LICENSE-EXCEPTION.md)). A new dependency needs a
  compatible license; then regenerate the notices (`BUILDING.md`).
- **Language:** talk to the user in Russian. Code, comments, commits and docs are in English.
- **Checks run in Docker only**, no toolchains on the host: `SERVER_DIR=<server checkout>/backend scripts/docker-check.sh`
  (through `sg docker -c '…'` if needed). `--quick` skips the APK; run the full check, with `SERVER_DIR`, before pushing.
  Runs are serialized by a lock. Image and cache volumes `messenger-flutter:*`, `msgr-cache-*` are kept; remove any others you
  create. iOS is built on the user's Mac.
- **Git flow:** every feature on its own branch from fresh `main`. Before finishing, have a fresh subagent without
  prior context review the diff, fix valid findings, run the full check, commit and push the branch. Do **not** create
  a PR or merge into `main` until the user explicitly approves.
- **Git author:** `git -c user.name=riderufa -c user.email=54117582+riderufa@users.noreply.github.com commit …`.
  Don't change the global git config.
- **Stack:** `material_ui`, Riverpod 3 without codegen, strings in `lib/l10n/` (English primary, Russian). libsignal through
  flutter_rust_bridge (`native/`; generated bindings in `lib/crypto/native/`). Local data in SQLCipher; `SignalStore.unit()`
  commits protocol state together with messages and outbox rows. Schema version 1 (`lib/storage/app_db.dart`) is frozen:
  every schema change must bump `AppDb.version`, add a migration step in `AppDb.migrations`, and add a test migrating a
  populated database from the previous version. Do not change the secure-storage format (`lib/storage/secure_store.dart`)
  without keeping support for the previous format.
