#!/usr/bin/env bash
# Build-only workflow for a prepared x86_64 Linux Rust/Zig toolchain.
# No SSH, no installation, no updater or station settings modified.
set -euo pipefail
umask 077
KIT=$(cd -- "$(dirname -- "$0")" && pwd -P)
BASE=${PULSAR_BUILD_ROOT:-/mnt/pulsar-build}
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# -le 1 ]] || fail "Usage: bash build-wake.sh [upstream-ref]"
ref=${1:-}
[[ "$ref" != -* ]] || fail "Invalid upstream-ref"
[[ $(uname -m) == x86_64 && $(uname -s) == Linux ]] || fail "Expected x86_64 Linux"
mountpoint -q "$BASE" || fail "Build volume is not mounted: $BASE"
BASE=$(cd -- "$BASE" && pwd -P)
for dir in rustup cargo zig bin tmp cache; do
    [[ -d "$BASE/$dir" ]] || fail "Missing prepared toolchain directory: $BASE/$dir"
done
export RUSTUP_HOME="$BASE/rustup"
export CARGO_HOME="$BASE/cargo"
export TMPDIR="$BASE/tmp"
export XDG_CACHE_HOME="$BASE/cache"
export ZIG_GLOBAL_CACHE_DIR="$BASE/cache/zig"
export ZIG_LOCAL_CACHE_DIR="$BASE/cache/zig-local"
export CARGO_BUILD_JOBS=1 RUST_TEST_THREADS=1 PULSAR_JOBS=1
export PATH="$BASE/bin:$CARGO_HOME/bin:$BASE/zig:$PATH"
for cmd in git cargo cargo-zigbuild rustc rustup zig make cmake ninja readelf sha256sum nice tee flock; do
    command -v "$cmd" >/dev/null || fail "Missing command: $cmd"
done
[[ $(zig version) == 0.14.1 ]] || fail "Expected Zig 0.14.1; verify toolchain compatibility first"
# A fresh checkout/build may use several GiB. Never delete existing builds.
available=$(df -Pk "$BASE" | awk 'END {print $4}')
[[ "$available" =~ ^[0-9]+$ && "$available" -ge 5242880 ]] ||
    fail "Less than 5 GiB free on build volume. Review disk usage; no automatic deletion."
exec 9>"$BASE/.hackalice-build.lock"
flock -n 9 || fail "Another HackAlice build is running"
mkdir -p "$BASE/runs"
RUN=$(mktemp -d "$BASE/runs/wake.XXXXXXXX")
echo "Build workspace: $RUN"
trap 'rc=$?; if ((rc)); then echo "Build failed; kept workspace: $RUN" >&2; fi' EXIT
if [[ -n "$ref" ]]; then
    sh "$KIT/prepare.sh" wake-clean "$RUN/src" "$ref" 2>&1 | tee "$RUN/prepare.log"
else
    sh "$KIT/prepare.sh" wake-clean "$RUN/src" 2>&1 | tee "$RUN/prepare.log"
fi
cd "$RUN/src"
marker="$RUN/src/.git/hackalice-kit-ready"
[[ -f "$marker" ]] || fail "Source preparation incomplete"
grep -Fxq 'profile=wake-clean' "$marker"
base=$(sed -n 's/^base=//p' "$marker")
[[ "$(git rev-parse HEAD)" == "$base" ]] || fail "Unexpected source revision"
if [[ "$base" == 37e2fe1c7e3438f05ebc7f8f1fc53030feb675e3 ]]; then
    version=v0.6.2-7-g37e2fe1-wake-clean
elif [[ "$base" == df2cc5a960b2fdaba81e3e426b1ecd8a074e5e19 ]]; then
    version=v0.7.0-hackalice-wake
else
    release=$(git describe --tags --match 'v*' --long "$base") ||
        fail "Could not identify upstream release; inspect selected revision"
    version="$release-hackalice-candidate"
fi
git diff --binary HEAD > "$RUN/source-before-format.patch"
cd satellite
{
    echo "commit=$base"
    echo "version=$version"
    grep '^wake_controls=' "$marker"
    rustc --version
    cargo --version
    cargo-zigbuild --version
    zig version
    cmake --version | sed -n '1p'
} | tee "$RUN/toolchain.log"
cargo fmt --all
git diff --check HEAD
git diff --binary HEAD > "$RUN/source-built.patch"
nice -n 15 cargo test -p pulsar-audio --lib --locked wake_ 2>&1 | tee "$RUN/test-audio.log"
nice -n 15 cargo test -p pulsar --bin pulsar --locked wake_cue_table 2>&1 | tee "$RUN/test-cue.log"
# Cargo treats zero matching tests as success. Refuse that outcome.
grep -Eq '^test result: ok\. [1-9][0-9]* passed;' "$RUN/test-audio.log"
grep -Eq '^test result: ok\. [1-9][0-9]* passed;' "$RUN/test-cue.log"
if grep -Fxq 'wake_controls=on' "$marker"; then
    nice -n 15 cargo test --locked -p pulsar -p pulsar-esphome -p pulsar-media wake_end \
        2>&1 | tee "$RUN/test-wake-end.log"
    for test in wake_end_gain_uses_original_cue_levels \
        wake_end_volume_defaults_for_old_files_and_survives_reload \
        wake_end_volume_is_listed_validated_and_replayed_without_a_clock \
        wake_end_item_gain_is_reset_for_regular_announcements \
        wake_end_item_gain_is_bounded_to_unit_interval; do
        grep -Eq "^test .*::${test} \.\.\. ok$" "$RUN/test-wake-end.log"
    done
    grep -Eq '^test .*::wake_diagnostics_default_on_and_global_off_overrides_individual_flags \.\.\. ok$' "$RUN/test-audio.log"
    grep -Eq '^test .*::wake_clean_diagnostics_off_keeps_causal_echo_reduction \.\.\. ok$' "$RUN/test-audio.log"
fi
if command -v ionice >/dev/null; then
    nice -n 15 ionice -c 2 -n 7 make ARCH=armhf -j1 VERSION="$version" binary 2>&1 | tee "$RUN/build.log"
else
    nice -n 15 make ARCH=armhf -j1 VERSION="$version" binary 2>&1 | tee "$RUN/build.log"
fi
readelf -h build/armhf/pulsar | grep -E 'Machine: +ARM$'
readelf -h build/armhf/pulsar | grep 'hard-float ABI'
mkdir "$RUN/artifacts.tmp"
cp -p build/armhf/pulsar "$RUN/artifacts.tmp/pulsar"
cp "$RUN/source-built.patch" "$RUN/artifacts.tmp/source.patch"
cp "$RUN/toolchain.log" "$RUN/artifacts.tmp/BUILD-INFO"
printf 'status=build-only-not-approved-for-install\n' >> "$RUN/artifacts.tmp/BUILD-INFO"
(
    cd "$RUN/artifacts.tmp"
    sha256sum pulsar source.patch BUILD-INFO > SHA256SUMS
    sha256sum -c SHA256SUMS
)
mv "$RUN/artifacts.tmp" "$RUN/artifacts"
echo "BUILD SUCCESS: $RUN/artifacts"
echo "No device/HA modified. Review and test candidate before deployment."
