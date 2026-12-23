# Client build image: Flutter + Rust + Android SDK/NDK, used by scripts/docker-check.sh.
# Tag: messenger-flutter:<flutter version>-rust<RUST_IMAGE_REV>. Kept as a build cache;
# bump RUST_IMAGE_REV in docker-check.sh when this file changes.
#
# Built on top of messenger-flutter:<flutter version> (Flutter SDK only), which
# docker-check.sh builds first if it is missing.
ARG BASE
FROM ${BASE}

ARG RUST_VERSION
ARG FRB_VERSION
ARG ANDROID_PLATFORM
ARG ANDROID_BUILD_TOOLS
ARG ANDROID_NDK
ARG ANDROID_CMDLINE_TOOLS

# Rust build deps (protoc for libsignal's prost-build, clang/cc for ring-like crates),
# JDK 17 for Gradle/AGP, libsqlite3 for sqflite_common_ffi in flutter test.
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential clang pkg-config protobuf-compiler libsqlite3-dev \
      openjdk-17-jdk-headless \
 && rm -rf /var/lib/apt/lists/*

ENV RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/opt/cargo \
    ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
ENV PATH=/opt/cargo/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:/opt/flutter/bin:$PATH

# Pinned Rust: the version from native/rust-toolchain.toml (docker-check.sh passes
# it); Cargokit uses the same one through native/cargokit.yaml.
# rustfmt: flutter_rust_bridge_codegen formats the generated Rust with it.
RUN test -n "${RUST_VERSION}" \
 && curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain ${RUST_VERSION} \
      --component rustfmt \
 && rustup target add --toolchain ${RUST_VERSION} x86_64-unknown-linux-gnu aarch64-linux-android x86_64-linux-android \
 && cargo install flutter_rust_bridge_codegen --version ${FRB_VERSION} --locked \
 && rm -rf /opt/cargo/registry /opt/cargo/git

RUN mkdir -p ${ANDROID_HOME}/cmdline-tools \
 && curl -fsSL "https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_CMDLINE_TOOLS}_latest.zip" -o /tmp/clt.zip \
 && unzip -q /tmp/clt.zip -d ${ANDROID_HOME}/cmdline-tools \
 && mv ${ANDROID_HOME}/cmdline-tools/cmdline-tools ${ANDROID_HOME}/cmdline-tools/latest \
 && rm /tmp/clt.zip \
 && yes | sdkmanager --licenses >/dev/null \
 && sdkmanager --install "platform-tools" "platforms;${ANDROID_PLATFORM}" \
      "build-tools;${ANDROID_BUILD_TOOLS}" "ndk;${ANDROID_NDK}" >/dev/null \
 && flutter config --android-sdk ${ANDROID_HOME} >/dev/null

# Gradle in a container: no daemon, and a heap that fits next to cargo on a small host
# (android/gradle.properties asks for 8 GiB; the user-home file takes precedence).
RUN mkdir -p /root/.gradle \
 && printf 'org.gradle.jvmargs=-Xmx3g -XX:MaxMetaspaceSize=1g\norg.gradle.daemon=false\n' \
      > /root/.gradle/gradle.properties

# Warm the Gradle wrapper and Android Gradle plugin caches with a throwaway app
# created by the same Flutter version (same AGP/Gradle as android).
RUN cd /tmp && flutter create --platforms=android --org app.warmup warmup >/dev/null \
 && cd warmup && flutter build apk --debug --target-platform android-arm64 >/dev/null \
 && cd / && rm -rf /tmp/warmup
