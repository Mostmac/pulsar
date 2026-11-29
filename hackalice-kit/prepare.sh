#!/bin/sh
# Create an independent source checkout; never install to a station.
set -eu
umask 077
KIT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
UPSTREAM=https://github.com/Morvex885/pulsar.git
FORK=https://github.com/Mostmac/pulsar.git
LEGACY_BASE=1a45067e30f9f9081252a65f87242e2a5659d25a
LEGACY=6385a0b1b0f5c61277cd181c14f06d803155cc33
LAB_BASE=37e2fe1c7e3438f05ebc7f8f1fc53030feb675e3
WAKE_BASE=df2cc5a960b2fdaba81e3e426b1ecd8a074e5e19

usage() {
    echo "Usage: sh prepare.sh legacy|wake-corr-lab|wake-clean NEW_DIRECTORY [upstream-ref]" >&2
    echo "wake-clean defaults to Pulsar v0.7.0. An upstream-ref may be specified for legacy or wake-clean." >&2
    exit 2
}
fail() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
profile=$1
dest=$2
ref=${3:-}
case "$profile" in
    legacy|wake-clean) ;;
    wake-corr-lab) [ -z "$ref" ] || usage ;;
    *) usage ;;
esac
case "$ref" in -*) usage ;; esac
[ -n "$dest" ] || usage
[ ! -e "$dest" ] && [ ! -L "$dest" ] || fail "Destination already exists; choose a new directory."
command -v git >/dev/null || fail "git is required."
# Check the archived patches before creating the destination.
check_hash() {
    expected=$1
    file=$2
    if command -v sha256sum >/dev/null; then
        actual=$(sha256sum "$file" | awk '{print $1}')
    elif command -v shasum >/dev/null; then
        actual=$(shasum -a 256 "$file" | awk '{print $1}')
    else
        fail "SHA-256 utility is required."
    fi
    [ "$actual" = "$expected" ] || fail "Invalid patch checksum: $file"
}
if [ "$profile" = wake-corr-lab ] || [ "$profile" = wake-clean ]; then
    check_hash 7791c1fd8aca134d9a56640509ece23a112372c5d3b01f7108ce9fc3b5937c3e "$KIT/patches/wake-levels-37e2fe1.patch"
    check_hash b31453d3a374e7e1b92dfb9fb17ce0e1d1056ad285424915729949177f4437f9 "$KIT/patches/wake-corr-37e2fe1.patch"
fi
if [ "$profile" = wake-clean ]; then
    check_hash f7979172f654cb791981c0ed7169015dc9fd7c11e702af76bd7d247d53919ef4 "$KIT/patches/wake-clean-37e2fe1.patch"
fi
# mkdir, rather than mkdir -p here, ensures we never touch an existing checkout.
mkdir -- "$dest"
dest=$(CDPATH= cd -- "$dest" && pwd -P)
tmp=$(mktemp -d)
ready=0
wake_controls=off
cleanup() {
    rc=$?
    trap - EXIT
    rm -rf -- "$tmp"
    if [ "$ready" = 0 ]; then
        printf 'Preparation incomplete. Separate checkout kept at %s. Do not build or deploy it.\n' "$dest" >&2
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
git -C "$dest" init -q
git -C "$dest" remote add upstream "$UPSTREAM"
git -C "$dest" remote add custom "$FORK"
g() { git -C "$dest" "$@"; }
fetch_exact() {
    g fetch --no-tags "$1" "$2"
    [ "$(g rev-parse FETCH_HEAD)" = "$2" ] || fail "Fetched revision differs from expected commit."
}
apply_checked() {
    g apply --check --index -- "$1"
    g apply --index -- "$1"
}
case "$profile" in
    legacy)
        fetch_exact custom "$LEGACY"
        g merge-base --is-ancestor "$LEGACY_BASE" "$LEGACY" || fail "Legacy history does not match."
        if [ -z "$ref" ]; then
            g checkout -q --detach "$LEGACY"
            base=$LEGACY
            status=legacy-source
        else
            # All committed legacy changes, not unpublished working-tree differences.
            g diff --binary "$LEGACY_BASE" "$LEGACY" > "$tmp/legacy.patch"
            [ -s "$tmp/legacy.patch" ] || fail "Legacy patch is empty."
            g fetch --no-tags upstream "$ref"
            base=$(g rev-parse FETCH_HEAD)
            g checkout -q --detach "$base"
            apply_checked "$tmp/legacy.patch"
            status=untested-port
        fi
        ;;
    wake-corr-lab|wake-clean)
        if [ -z "$ref" ]; then
            if [ "$profile" = wake-clean ]; then base=$WAKE_BASE; else base=$LAB_BASE; fi
            fetch_exact upstream "$base"
        else
            # Fetch a selected upstream revision and tags for a traceable version.
            # Applying cleanly is NOT a compatibility or hardware test.
            g fetch --tags upstream "$ref"
            base=$(g rev-parse 'FETCH_HEAD^{commit}')
            status=untested-port
        fi
        if [ "$base" = "$LAB_BASE" ]; then status=known-source; fi
        if [ "$base" = "$WAKE_BASE" ]; then status=release-source; fi
        if [ "$profile" = wake-clean ] && [ "$base" != "$LAB_BASE" ]; then
            check_hash 16070753c31718c83390fadeadf22b28d1df1edf5d9b12c930b5c45dc18e82ad "$KIT/patches/wake-end-volume-df2cc5a.patch"
            check_hash cf9100668004c4c85ae960ca850b9bbad6c2a08194b871fdf30aadd2f6364c2b "$KIT/patches/wake-diagnostics-df2cc5a.patch"
        fi
        g checkout -q --detach "$base"
        apply_checked "$KIT/patches/wake-levels-37e2fe1.patch"
        apply_checked "$KIT/patches/wake-corr-37e2fe1.patch"
        if [ "$profile" = wake-clean ]; then
            apply_checked "$KIT/patches/wake-clean-37e2fe1.patch"
            if [ "$base" != "$LAB_BASE" ]; then
                apply_checked "$KIT/patches/wake-end-volume-df2cc5a.patch"
                apply_checked "$KIT/patches/wake-diagnostics-df2cc5a.patch"
                wake_controls=on
            fi
        else
            status=diagnostic-only
        fi
        ;;
esac
g diff --cached --check
g diff --check
# Mark only a fully prepared checkout. Store metadata inside .git, not source.
printf 'profile=%s\nbase=%s\nstatus=%s\nlegacy_commit=%s\nwake_controls=%s\n' \
    "$profile" "$base" "$status" "$LEGACY" "$wake_controls" > "$dest/.git/hackalice-kit-ready"
ready=1
printf 'PREPARED: %s\nprofile=%s\nbase=%s\nstatus=%s\n' "$dest" "$profile" "$base" "$status"
printf '%s\n' "No station or HA was modified. Review and test before installation."
