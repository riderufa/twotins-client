# iOS: Cargokit builds native as a static library in an Xcode build phase
# and force-loads it into the messenger_signal_native plugin framework (with
# `use_frameworks!` in ios/Podfile); lib/main.dart opens that framework
# explicitly via ExternalLibrary.open. Builds only on macOS (Xcode + rustup with
# aarch64-apple-ios / aarch64-apple-ios-sim).
Pod::Spec.new do |s|
  s.name             = 'messenger_signal_native'
  s.version          = '0.0.1'
  s.summary          = 'Crypto core (libsignal via flutter_rust_bridge), built by Cargokit.'
  s.homepage         = 'https://twotins.app'
  s.license          = { :type => 'AGPL-3.0-only' }
  s.author           = { 'Messenger' => 'dev@localhost' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.resources        = ['PrivacyInfo.xcprivacy']
  s.dependency 'Flutter'
  s.platform = :ios, '16.0'
  s.swift_version = '5.0'

  s.script_phase = {
    :name => 'Build Rust library',
    # Relative path to the crate, then the library name.
    :script => 'sh "$PODS_TARGET_SRCROOT/../cargokit/build_pod.sh" ../../native messenger_signal',
    :execution_position => :before_compile,
    :input_files => ['${BUILT_PRODUCTS_DIR}/cargokit_phony'],
    :output_files => ["${BUILT_PRODUCTS_DIR}/libmessenger_signal.a"],
  }
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    'OTHER_LDFLAGS' => '-force_load ${BUILT_PRODUCTS_DIR}/libmessenger_signal.a',
  }
end
