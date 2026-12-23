# messenger_signal_native

Glue that builds the Rust crypto core (`../native`, crate `messenger_signal`) into the app.
It is a Flutter FFI plugin without Dart code; the Dart bindings live in `../lib/crypto/native`.

- `cargokit/` is [Cargokit](https://github.com/irondash/cargokit) as shipped by
  `flutter_rust_bridge_codegen` 2.13.0 (the FRB "builtin" integration). Local change:
  `gradle/plugin.gradle` does not add the 32-bit `android-x86` target to debug builds, and
  `build_tool` accepts a pinned version (e.g. `1.100.1`) as `toolchain` in `../native/cargokit.yaml`,
  not only stable/beta/nightly.
- Android: Gradle calls Cargokit, which runs `rustup run <toolchain> cargo build --target <abi>`
  (toolchain from `../native/cargokit.yaml`; rustup installs it if missing)
  with the app's NDK. Needs rustup with `aarch64-linux-android` and `x86_64-linux-android`
  and `protoc` (libsignal's build script).
- iOS: the podspec runs Cargokit in an Xcode build phase (macOS only).
