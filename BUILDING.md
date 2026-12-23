# Building the TwoTins client from source

This repository is self-contained: it is enough to build the Android and iOS apps. The server is a separate
program that the client talks to over HTTPS and WebSocket; it is not needed to build the client.

## Toolchain

| Tool | Version |
| --- | --- |
| Flutter | the one in `.fvmrc` |
| Rust (rustup) | the one in `native/rust-toolchain.toml`; `native/cargokit.yaml` names the same |
| Rust targets | `aarch64-linux-android`, `x86_64-linux-android`; for iOS `aarch64-apple-ios` (and `aarch64-apple-ios-sim`) |
| `protoc` | any recent version (needed by libsignal) |
| Android | JDK 17, SDK platform 36, build tools 36.0.0, NDK 28.2.13676358, CMake |
| iOS | macOS with Xcode and CocoaPods |

Dependency versions are pinned in `pubspec.lock`, `native/Cargo.lock` and `ios/Podfile.lock`. Cargo downloads
the source of libsignal from Signal's repository at the commit in `native/Cargo.lock`.

The sources of all Rust dependencies, including libsignal, are also published next to each build as
`twotins-client-<version>-vendor.tar.gz`. To build the Rust code from them without network access, unpack that archive
in the same place as the client archive: it adds `native/vendor/` and `.cargo/config.toml`, whose `[source]` sections make
Cargo use those copies. Flutter, Gradle and CocoaPods still download their own packages.

## Android

```bash
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64,android-x64 \
  --dart-define=API_BASE_URL=https://<your-server>
```

The release build is signed with the debug key of your machine (`android/app/build.gradle.kts`).

## iOS (macOS only)

```bash
flutter pub get --enforce-lockfile
flutter build ios --release --dart-define=API_BASE_URL=https://<your-server>
```

Choose your own development team and bundle id in Xcode (`ios/Runner.xcworkspace`).

## Running your own build

- **Server:** the TwoTins server is not open source and is not part of this source code. A client you build
  yourself cannot sign in to the TwoTins server: passkeys are bound to its domain and to the signature of the
  official app. You need a compatible server of your own with its own domain: change `webcredentials:` in
  `ios/Runner/Runner.entitlements` and `RunnerDebug.entitlements`, and let the server publish your app id and signing certificate.
- **Push on Android:** replace `android/app/google-services.json` with the file of your own Firebase project.

## For maintainers: publishing the source of a build

Every build given to anyone else needs a tag `v<version>+<build>` (the `version` in `pubspec.yaml`), and the
source of exactly that commit must be available next to the build. The About screen links to this tag, built from the
version and build number of the app: with `--build-number`, tag with the number you passed.
Don't publish APKs built with `--split-per-abi`: Flutter changes their version code, so the link would not match the tag.

1. If dependencies changed, regenerate the notices (Android SDK and cargo needed; the generator fails on
   a component without a known license) and commit the result:
   ```bash
   flutter pub get --enforce-lockfile
   flutter build apk --config-only --release
   dart run tool/gen_notices.dart
   ```
2. Tag the commit the build is made from, for example `v1.0.0+1`.
3. Export the source of the tag:
   ```bash
   git archive --prefix=twotins-client/ -o twotins-client-1.0.0+1.tar.gz v1.0.0+1
   ```
4. Export the sources of the Rust dependencies, starting from the archive of step 3 so that they match its
   `native/Cargo.lock`. The config goes into the root of the client, not into `native/`, because Cargokit runs
   Cargo from the `build/` directory:
   ```bash
   tar xzf twotins-client-1.0.0+1.tar.gz
   cd twotins-client
   mkdir .cargo
   cargo vendor --locked --manifest-path native/Cargo.toml native/vendor > .cargo/config.toml
   cd ..
   tar czf twotins-client-1.0.0+1-vendor.tar.gz twotins-client/.cargo twotins-client/native/vendor
   ```
   Publish both archives next to the build and keep them available for as long as the build is offered.
5. Check that nothing secret was committed since the previous build.
