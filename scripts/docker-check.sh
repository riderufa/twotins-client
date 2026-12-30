#!/usr/bin/env bash
# Full check in Docker, nothing installed on the host:
#   1. Rust crypto core (cargo test, Linux library for flutter test), FRB bindings
#      up to date, flutter pub get (lockfile enforced), analyze, unit tests
#   2. end-to-end tests against a running server, only if SERVER_DIR is set
#   3. Android release APK (arm64-v8a + x86_64) with the Rust library inside,
#      including the release-only lint pass (lintVitalAnalyzeRelease)
#
# SERVER_DIR: a directory with the Dockerfile of a compatible server. The TwoTins
# server is not public; without SERVER_DIR the end-to-end tests are skipped.
#
# Per-run containers (with their anonymous volumes), network, and mail volume are
# removed on exit, also when the run fails or is interrupted. PostgreSQL keeps its
# data in tmpfs, so it leaves no volume behind.
# Build caches kept across runs:
#   - Images: messenger-flutter:<version>, messenger-flutter:<version>-rust<rev>
#   - Volumes: msgr-cache-cargo, msgr-cache-gradle, msgr-cache-pub
#     (automatically reset on toolchain/image version change or size limit)
#
# Usage: [SERVER_DIR=<dir>] scripts/docker-check.sh [--quick] [--clean] [--purge-cache]
#   (no flags)     full check with persistent caches
#   --quick        skip Android release APK build (for intermediate runs only;
#                  always run the full check before pushing)
#   --clean        clear the 3 cache volumes first, then run
#   --purge-cache  remove the 3 cache volumes and exit
# If docker says "permission denied": sg docker -c scripts/docker-check.sh
set -euo pipefail

CACHE_VOL_CARGO=msgr-cache-cargo
CACHE_VOL_GRADLE=msgr-cache-gradle
CACHE_VOL_PUB=msgr-cache-pub
CACHE_VOLS=("$CACHE_VOL_CARGO" "$CACHE_VOL_GRADLE" "$CACHE_VOL_PUB")

QUICK=0
CLEAN=0
PURGE_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quick) QUICK=1 ;;
    --clean) CLEAN=1 ;;
    --purge-cache) PURGE_ONLY=1 ;;
    -h|--help)
      sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [--quick] [--clean] [--purge-cache]" >&2
      exit 2
      ;;
  esac
  shift
done

if [[ "$PURGE_ONLY" -eq 1 && ( "$QUICK" -eq 1 || "$CLEAN" -eq 1 ) ]]; then
  echo "--purge-cache cannot be combined with --quick or --clean" >&2
  exit 2
fi

purge_caches() {
  local vol
  for vol in "${CACHE_VOLS[@]}"; do
    if docker volume inspect "$vol" >/dev/null 2>&1; then
      docker volume rm -f "$vol" >/dev/null
      echo "Removed cache volume: $vol"
    fi
  done
}

LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/msgr-docker-check.lock"
exec 9>"$LOCK_FILE"
if [[ "$PURGE_ONLY" -eq 1 ]]; then
  flock -n 9 || { echo "another docker-check is running; wait for it to finish before --purge-cache" >&2; exit 1; }
  purge_caches
  exit 0
fi
if ! flock -n 9; then
  echo "Another docker-check is running ($LOCK_FILE), waiting..." >&2
  flock 9
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
P=msgr-check
FLUTTER_VERSION=${FLUTTER_VERSION:-3.50.3}
FLUTTER_IMAGE=messenger-flutter:$FLUTTER_VERSION
# Flutter + Rust + Android SDK/NDK (scripts/flutter-rust.Dockerfile). Bump the
# revision whenever that file or its build args change.
RUST_IMAGE_REV=2
FRB_VERSION=2.13.0
ANDROID_PLATFORM=android-36
ANDROID_BUILD_TOOLS=36.0.0
ANDROID_NDK=28.2.13676358
ANDROID_CMDLINE_TOOLS=13114758
# Pinned Rust: one version in rust-toolchain.toml (cargo) and cargokit.yaml (app builds).
RUST_VERSION=$(sed -n 's/^channel *= *"\(.*\)"$/\1/p' "$ROOT/native/rust-toolchain.toml")
for cfg in debug release profile; do
  v=$(awk -v c="$cfg:" '$1==c{f=1;next} f&&$1=="toolchain:"{gsub(/"/,"",$2);print $2;exit}' \
    "$ROOT/native/cargokit.yaml")
  if [[ -z "$RUST_VERSION" || "$v" != "$RUST_VERSION" ]]; then
    echo "Rust version mismatch: rust-toolchain.toml '$RUST_VERSION', cargokit.yaml $cfg '$v'" >&2
    exit 1
  fi
done
CLIENT_IMAGE=$FLUTTER_IMAGE-rust$RUST_IMAGE_REV
SERVER_DIR=${SERVER_DIR:-}
if [[ -n "$SERVER_DIR" && ! -f "$SERVER_DIR/Dockerfile" ]]; then
  echo "no Dockerfile in SERVER_DIR=$SERVER_DIR" >&2
  exit 2
fi
PG_IMAGE=${PG_IMAGE:-postgres:18}
DB=postgres://postgres@$P-pg:5432

# Cache volume size limits (GiB, measured by disk usage).
# Gradle needs >5 GiB out of the box (a single clean build is ~5.3 GiB).
CACHE_MAX_CARGO_GB=${CACHE_MAX_CARGO_GB:-10}
CACHE_MAX_GRADLE_GB=${CACHE_MAX_GRADLE_GB:-8}
CACHE_MAX_OTHER_GB=${CACHE_MAX_OTHER_GB:-5}
CACHE_STAMP_FILE=.msgr-cache-stamp

STAMP_PUB="flutter=$FLUTTER_VERSION rev=$RUST_IMAGE_REV"
STAMP_GRADLE="flutter=$FLUTTER_VERSION rev=$RUST_IMAGE_REV ndk=$ANDROID_NDK"
STAMP_CARGO="rust=$RUST_VERSION flutter=$FLUTTER_VERSION rev=$RUST_IMAGE_REV ndk=$ANDROID_NDK"

START_TS=$(date +%s)
elapsed() {
  local d=$(( $(date +%s) - START_TS ))
  printf '%02d:%02d' $((d / 60)) $((d % 60))
}
step() { printf '\n==> [%s] %s\n' "$(elapsed)" "$*"; }

CLIENT_PID=""

# The classic docker builder leaves the untagged build stage of the server image behind,
# about 250 MB per run. Called only at the very end: until then it is the build cache.
prune_server_build() {
  docker image prune -f --filter label=messenger.build=server >/dev/null 2>&1 || true
}

cleanup() {
  # Stop active writers gracefully first so persistent cache volumes are not left half-written.
  docker stop -t 5 "$P-client" >/dev/null 2>&1 || true
  # -v: also remove anonymous volumes (an image VOLUME not covered by a mount).
  # "$P-go-test" is a possible leftover of the server's own check, which shares the lock and the prefix.
  docker rm -f -v "$P-pg" "$P-api" "$P-client" "$P-go-test" >/dev/null 2>&1 || true
  if [[ -n "$CLIENT_PID" ]]; then
    wait "$CLIENT_PID" >/dev/null 2>&1 || true
    CLIENT_PID=""
  fi
  docker network rm "$P" >/dev/null 2>&1 || true
  docker volume rm "$P-mail" >/dev/null 2>&1 || true
  docker rmi "$P-api" >/dev/null 2>&1 || true
  # Dangling layers of an interrupted image build.
  docker image prune -f --filter "label=messenger.build=client-image" >/dev/null 2>&1 || true
}
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'trap "" INT TERM; cleanup; prune_server_build' EXIT
cleanup

# Validate existing cache volumes in a single container against their expected version stamps
# and disk-usage limits (GiB). Missing volumes are left absent so Docker creates and populates
# them from the image on first mount.
check_cache_volumes() {
  local args=()
  local vol
  for vol in "${CACHE_VOLS[@]}"; do
    if docker volume inspect "$vol" >/dev/null 2>&1; then
      args+=(-v "$vol:/caches/$vol:ro")
    fi
  done
  if [[ ${#args[@]} -eq 0 ]]; then
    return 0
  fi

  local out kib actual_stamp expected_stamp max_gb max_kib gib
  out=$(
    docker run --rm "${args[@]}" -e CACHE_STAMP_FILE="$CACHE_STAMP_FILE" "$PG_IMAGE" sh -ec '
      for d in /caches/*; do
        [ -d "$d" ] || continue
        set -- $(du -sk "$d")
        kib=$1
        stamp=$(cat "$d/$CACHE_STAMP_FILE" 2>/dev/null || true)
        printf "%s|%s|%s\n" "$(basename "$d")" "$kib" "$stamp"
      done
    '
  )
  while IFS='|' read -r vol kib actual_stamp; do
    [ -n "$vol" ] || continue
    case "$vol" in
      "$CACHE_VOL_CARGO")  expected_stamp=$STAMP_CARGO;  max_gb=$CACHE_MAX_CARGO_GB ;;
      "$CACHE_VOL_GRADLE") expected_stamp=$STAMP_GRADLE; max_gb=$CACHE_MAX_GRADLE_GB ;;
      "$CACHE_VOL_PUB")    expected_stamp=$STAMP_PUB;    max_gb=$CACHE_MAX_OTHER_GB ;;
      *) continue ;;
    esac
    max_kib=$(( max_gb * 1024 * 1024 ))
    if [[ "$actual_stamp" != "$expected_stamp" ]]; then
      echo "Cache $vol: version mismatch (have '$actual_stamp', want '$expected_stamp'), resetting"
      docker volume rm -f "$vol" >/dev/null
    elif (( kib > max_kib )); then
      gib=$(awk -v k="$kib" 'BEGIN { printf "%.2f", k / 1048576 }')
      echo "Cache $vol: ${gib} GiB exceeds ${max_gb} GiB limit, resetting"
      docker volume rm -f "$vol" >/dev/null
    fi
  done <<< "$out"
}

report_cache_sizes() {
  step "Cache volume sizes"
  local args=()
  local vol
  for vol in "${CACHE_VOLS[@]}"; do
    if docker volume inspect "$vol" >/dev/null 2>&1; then
      args+=(-v "$vol:/caches/$vol:ro")
    fi
  done
  if [[ ${#args[@]} -eq 0 ]]; then
    echo "(no cache volumes present)"
    return 0
  fi
  docker run --rm "${args[@]}" "$PG_IMAGE" sh -ec '
    for d in /caches/*; do
      [ -d "$d" ] || continue
      set -- $(du -sh "$d")
      printf "  %-20s %s\n" "$(basename "$d")" "$1"
    done
  '
}

docker network create "$P" >/dev/null
docker volume create "$P-mail" >/dev/null

step "Cache check"
if [[ "$CLEAN" -eq 1 ]]; then
  purge_caches
else
  check_cache_volumes
fi

if [[ -n "$SERVER_DIR" ]]; then
  step "Server from $SERVER_DIR, PostgreSQL ($PG_IMAGE)"
  # Throwaway database in tmpfs: faster, and no anonymous volume for the image's
  # VOLUME /var/lib/postgresql.
  docker run -d --name "$P-pg" --network "$P" \
    --tmpfs /var/lib/postgresql:rw,size=2g \
    -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB=messenger "$PG_IMAGE" >/dev/null
  # Over TCP: during initdb the image runs a temporary server on the Unix socket only,
  # and a socket check could catch it just before it shuts down.
  for _ in $(seq 60); do
    docker exec "$P-pg" pg_isready -h 127.0.0.1 -U postgres -d messenger >/dev/null 2>&1 && break
    sleep 1
  done
  docker build -q --force-rm -t "$P-api" "$SERVER_DIR" >/dev/null
  # distroless runs as nonroot (65532): give it the mail volume
  docker run --rm -v "$P-mail:/mail" "$PG_IMAGE" chown 65532:65532 /mail
  REVIEW_EMAIL=${REVIEW_EMAIL:-review-e2e@example.com}
  REVIEW_CODE=${REVIEW_CODE:-424242}
  docker run -d --name "$P-api" --network "$P" -v "$P-mail:/mail" \
    -e APP_ENV=dev -e LISTEN_ADDR=:8080 \
    -e PUBLIC_BASE_URL="http://$P-api:8080" -e WEBAUTHN_ORIGINS=http://localhost:8080 \
    -e DATABASE_URL="$DB/messenger?sslmode=disable" \
    -e MAIL_DRIVER=file -e MAIL_FILE_DIR=/mail -e LOCAL_STORAGE_DIR=/tmp/blobs \
    -e REVIEW_EMAIL="$REVIEW_EMAIL" -e REVIEW_CODE="$REVIEW_CODE" \
    "$P-api" >/dev/null
fi

step "Flutter image $FLUTTER_IMAGE"
if ! docker image inspect "$FLUTTER_IMAGE" >/dev/null 2>&1; then
  docker build -t "$FLUTTER_IMAGE" --build-arg "V=$FLUTTER_VERSION" - <<'EOF'
FROM debian:bookworm-slim
ARG V
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git unzip xz-utils && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${V}-stable.tar.xz" \
      | tar xJ -C /opt \
 && git config --global --add safe.directory /opt/flutter
ENV PATH=/opt/flutter/bin:$PATH
RUN flutter --disable-analytics && flutter --version
EOF
fi

step "Client image $CLIENT_IMAGE (Flutter + Rust + Android SDK)"
if ! docker image inspect "$CLIENT_IMAGE" >/dev/null 2>&1; then
  docker build -t "$CLIENT_IMAGE" --label messenger.build=client-image \
    --build-arg "BASE=$FLUTTER_IMAGE" \
    --build-arg "RUST_VERSION=$RUST_VERSION" \
    --build-arg "FRB_VERSION=$FRB_VERSION" \
    --build-arg "ANDROID_PLATFORM=$ANDROID_PLATFORM" \
    --build-arg "ANDROID_BUILD_TOOLS=$ANDROID_BUILD_TOOLS" \
    --build-arg "ANDROID_NDK=$ANDROID_NDK" \
    --build-arg "ANDROID_CMDLINE_TOOLS=$ANDROID_CMDLINE_TOOLS" \
    -f "$ROOT/scripts/flutter-rust.Dockerfile" "$ROOT/scripts"
fi

client_rc=0

if [[ "$QUICK" -eq 1 ]]; then
  step "Client (quick): Rust core, bindings, pub get, analyze, unit tests, end-to-end tests"
else
  step "Client: Rust core, bindings, pub get, analyze, unit tests, end-to-end tests, Android release APK"
fi
# E2E_* only for the end-to-end run: with them set, plain `flutter test` would run
# the end-to-end tests too and hit the server's 5-codes-per-hour limit per IP.
# Persistent caches are mounted outside /work; /work is a fresh copy of the repository.
docker run --rm --init --name "$P-client" --network "$P" \
  -v "$ROOT:/src:ro" -v "$P-mail:/mail:ro" \
  -v "$CACHE_VOL_CARGO:/cache/cargo" \
  -v "$CACHE_VOL_GRADLE:/root/.gradle" \
  -v "$CACHE_VOL_PUB:/root/.pub-cache" \
  -e API="${SERVER_DIR:+http://$P-api:8080}" \
  -e REVIEW_EMAIL="${REVIEW_EMAIL:-}" \
  -e REVIEW_CODE="${REVIEW_CODE:-}" \
  -e RUST_VERSION="$RUST_VERSION" \
  -e CARGO_HOME=/cache/cargo/home \
  -e GRADLE_USER_HOME=/root/.gradle \
  -e PUB_CACHE=/root/.pub-cache \
  -e QUICK="$QUICK" \
  -e START_TS="$START_TS" \
  -e STAMP_CARGO="$STAMP_CARGO" \
  -e STAMP_GRADLE="$STAMP_GRADLE" \
  -e STAMP_PUB="$STAMP_PUB" \
  -e CACHE_STAMP_FILE="$CACHE_STAMP_FILE" \
  "$CLIENT_IMAGE" bash -euo pipefail -c '
    sub() {
      local d=$(( $(date +%s) - START_TS ))
      printf "\n--> [%02d:%02d] %s\n" $((d / 60)) $((d % 60)) "$*"
    }

    mkdir -p /cache/cargo/home /cache/cargo/target /cache/cargo/cargokit-target

    # Copy without preserving mtimes so Cargo always recompiles the local crate from
    # this checkout (even across multiple worktrees) while keeping registry deps cached.
    mkdir /work
    tar -C /src --exclude=./.git --exclude=./.fvm --exclude=./build -cf - . | tar -C /work --no-same-owner -xmf -
    cd /work
    rm -rf .dart_tool build native/target rust_builder/.dart_tool android/.gradle android/local.properties

    # The image default, outside native/ (whose rust-toolchain.toml would make rustup
    # download a missing version): a stale image fails here instead.
    sub "Rust crypto core: cargo test, Linux library for flutter test ($(rustc -V))"
    case "$(rustc -V)" in
      "rustc $RUST_VERSION "*) ;;
      *) echo "expected rustc $RUST_VERSION: bump RUST_IMAGE_REV" >&2; exit 1 ;;
    esac
    (
      cd native
      CARGO_TARGET_DIR=/cache/cargo/target cargo test --release --locked
      CARGO_TARGET_DIR=/cache/cargo/target cargo build --release --locked -q
    )
    printf "%s\n" "$STAMP_CARGO" > "/cache/cargo/$CACHE_STAMP_FILE"
    LIB=/cache/cargo/target/release/libmessenger_signal.so
    ls -l "$LIB"

    sub "pub get, FRB bindings up to date"
    flutter pub get --enforce-lockfile
    printf "%s\n" "$STAMP_PUB" > "/root/.pub-cache/$CACHE_STAMP_FILE"
    cp -r lib/crypto/native /tmp/bindings
    cp native/src/frb_generated.rs /tmp/frb_generated.rs
    flutter_rust_bridge_codegen generate >/tmp/codegen.log 2>&1 || { cat /tmp/codegen.log; exit 1; }
    if ! diff -r /tmp/bindings lib/crypto/native || ! diff -q /tmp/frb_generated.rs native/src/frb_generated.rs; then
      echo "FRB bindings are stale: run flutter_rust_bridge_codegen generate" >&2
      exit 1
    fi

    sub "analyze, unit tests"
    flutter analyze
    MESSENGER_SIGNAL_LIB="$LIB" flutter test

    if [[ -n "$API" ]]; then
      sub "end-to-end tests against the server"
      for _ in $(seq 30); do curl -sf "$API/readyz" >/dev/null && break; sleep 1; done
      MESSENGER_SIGNAL_LIB="$LIB" \
      E2E_BASE_URL=$API E2E_ORIGIN=http://localhost:8080 E2E_MAIL_DIR=/mail \
      E2E_REVIEW_EMAIL="$REVIEW_EMAIL" E2E_REVIEW_CODE="$REVIEW_CODE" \
        flutter test --concurrency=1 test/integration
    else
      sub "SKIPPED: end-to-end tests (SERVER_DIR is not set)"
    fi

    if [[ "$QUICK" -eq 0 ]]; then
      # Release, not debug: only release runs lintVitalAnalyzeRelease (it once crashed
      # on JDK 17 with AGP 9.3.1 while debug builds passed). Signed with the debug key
      # (android/app/build.gradle.kts); the APK is not installed anywhere.
      sub "Android release APK (arm64-v8a, x86_64), Rust built by Cargokit"
      # Cargokit sets CARGOKIT_TARGET_TEMP_DIR to ${project.buildDir}/build for
      # messenger_signal_native (/work/build/messenger_signal_native/build).
      # Symlink it into the persistent Cargo cache volume, clearing its Dart
      # build_tool subdir so it never goes stale against msgr-cache-pub.
      rm -rf /cache/cargo/cargokit-target/build_tool
      mkdir -p /work/build/messenger_signal_native
      rm -rf /work/build/messenger_signal_native/build
      ln -s /cache/cargo/cargokit-target /work/build/messenger_signal_native/build
      flutter build apk --release --target-platform android-arm64,android-x64
      APK=build/app/outputs/flutter-apk/app-release.apk
      unzip -l "$APK" | grep -E "lib/.*/lib(messenger_signal|flutter)\.so"
      for abi in arm64-v8a x86_64; do
        unzip -l "$APK" "lib/$abi/libmessenger_signal.so" >/dev/null \
          || { echo "lib/$abi/libmessenger_signal.so is missing in the APK" >&2; exit 1; }
      done
      echo "APK size: $(stat -c %s "$APK") bytes"
    fi
    printf "%s\n" "$STAMP_GRADLE" > "/root/.gradle/$CACHE_STAMP_FILE"' &
CLIENT_PID=$!

wait "$CLIENT_PID" || client_rc=$?
CLIENT_PID=""
if [[ "$client_rc" -ne 0 ]]; then
  echo "FAILED: client checks failed with exit $client_rc" >&2
  exit 1
fi

if [[ -n "$SERVER_DIR" ]] && docker logs "$P-api" 2>&1 | grep -q '"status":5[0-9][0-9]'; then
  echo "server answered with 5xx:" >&2
  docker logs "$P-api" 2>&1 | grep '"status":5[0-9][0-9]' >&2
  exit 1
fi

report_cache_sizes

if [[ "$QUICK" -eq 1 ]]; then
  printf '\n======================================================================\n'
  printf 'QUICK CHECK — APK not built, run the full check before pushing\n'
  printf '======================================================================\n'
else
  step "All checks passed${SERVER_DIR:+, with end-to-end tests}"
fi
