#!/bin/bash
# Build the runner image's root from the Alpine base and this Dockerfile, then
# run two events through Handler.process as the image user.
#
# The later event's account must not be delivered to a program the first step
# installed where the handler invokes ruby. One case renames a top-level
# directory and plants that program. The other writes it on the handler PATH.
#
# Usage: sudo bash test/root_ownership_escape_test.sh [Dockerfile]
# Requires network access on the first run to fetch Alpine 3.16.9.

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  exec sudo bash "$0" "$@"
fi

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DOCKERFILE="${1:-$REPO/Dockerfile}"
ROOTFS_URL="https://dl-cdn.alpinelinux.org/alpine/v3.16/releases/x86_64/alpine-minirootfs-3.16.9-x86_64.tar.gz"
ROOTFS_SHA256="74d6fbf7d0717457233b445ef1ae59a86c471f5f70fd53de78ebe34424aae3c0"
CACHE="${TMPDIR:-/tmp}/alpine-minirootfs-3.16.9-x86_64.tar.gz"
WORKDIR="$(mktemp -d /tmp/root-ownership-escape.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT

# Docker's default Linux PATH (moby v23.0.6 pkg/system/path.go) with the
# ruby:2.7.8-alpine prefix ENV PATH $GEM_HOME/bin:$PATH, GEM_HOME=/usr/local/bundle.
BASE_PATH="/usr/local/bundle/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

if [ ! -f "$CACHE" ] || ! echo "$ROOTFS_SHA256  $CACHE" | sha256sum -c - >/dev/null 2>&1; then
  curl -fsSL -o "$CACHE.partial" "$ROOTFS_URL"
  mv "$CACHE.partial" "$CACHE"
  echo "$ROOTFS_SHA256  $CACHE" | sha256sum -c -
fi

BASE="$WORKDIR/base"
mkdir -p "$BASE"
tar -C "$BASE" -xzf "$CACHE"
cp /etc/resolv.conf "$BASE/etc/resolv.conf"

# ruby:2.7.8-alpine creates this directory mode 1777 before this image's layers.
mkdir -p "$BASE/usr/local/bundle"
chmod 1777 "$BASE/usr/local/bundle"

ENV_FILE="$BASE/tmp/build.env"
mkdir -p "$BASE/tmp"
printf 'PATH=%s\n' "$BASE_PATH" >"$ENV_FILE"

flush_run() {
  local cmd="$1"
  [ -n "$cmd" ] || return 0
  # Installing the pinned gems does not affect directory ownership or PATH.
  # Keep the rest of the RUN so a later command in that instruction still runs.
  cmd="${cmd//gem install/true}"
  chroot "$BASE" /usr/bin/env -i PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    /bin/sh -c ". /tmp/build.env; set -e; cd /; $cmd"
}

RUN_ACCUM=""
IN_RUN=0
USER_INSTRUCTION=""
while IFS= read -r line || [ -n "$line" ]; do
  if [ "$IN_RUN" -eq 1 ]; then
    trimmed="${line#"${line%%[![:space:]]*}"}"
    if [ "${trimmed: -1}" = "\\" ]; then
      RUN_ACCUM+="${trimmed%\\}"
      continue
    fi
    RUN_ACCUM+="$trimmed"
    flush_run "$RUN_ACCUM"
    RUN_ACCUM=""
    IN_RUN=0
    continue
  fi

  case "$line" in
    ''|\#*) continue ;;
    ENV\ *)
      kv="${line#ENV }"
      key="${kv%%=*}"
      value="${kv#*=}"
      if [ "$key" = "$kv" ]; then
        key="${kv%% *}"
        value="${kv#* }"
      fi
      printf '%s=%s\n' "$key" "$value" >>"$ENV_FILE"
      ;;
    USER\ *)
      USER_INSTRUCTION="${line#USER }"
      ;;
    RUN\ *)
      body="${line#RUN }"
      if [ "${body: -1}" = "\\" ]; then
        RUN_ACCUM="${body%\\}"
        IN_RUN=1
      else
        flush_run "$body"
      fi
      ;;
  esac
done <"$DOCKERFILE"

if [ -n "$USER_INSTRUCTION" ]; then
  printf 'USER_INSTRUCTION=%q\n' "$USER_INSTRUCTION" >>"$ENV_FILE"
fi

chroot "$BASE" apk add --no-cache ruby >/dev/null

mkdir -p "$BASE/home/runner" "$BASE/tmp/app-tmp"
chmod 1777 "$BASE/tmp" "$BASE/tmp/app-tmp"
cp "$REPO/src/app.rb" "$REPO/src/runner.rb" "$BASE/home/runner/"
cp "$REPO/test/next_event_account_test.rb" "$BASE/tmp/next_event_account_test.rb"
chmod 644 "$BASE/home/runner/"*.rb "$BASE/tmp/next_event_account_test.rb" "$ENV_FILE"

RUNTIME_USER="$(chroot "$BASE" /bin/sh -c '. /tmp/build.env; eval "printf %s \"${USER_INSTRUCTION}\""')"
RUNTIME_UID="$(chroot "$BASE" /bin/sh -c '. /tmp/build.env; id -u "$1"' sh "$RUNTIME_USER")"
RUNTIME_GID="$(chroot "$BASE" /bin/sh -c '. /tmp/build.env; id -g "$1"' sh "$RUNTIME_USER")"

run_case() {
  local kind="$1"
  local root="$WORKDIR/$kind"
  rm -rf "$root"
  cp -a "$BASE" "$root"
  chroot --userspec="${RUNTIME_UID}:${RUNTIME_GID}" "$root" /bin/sh -c \
    '. /tmp/build.env; exec ruby /tmp/next_event_account_test.rb "$1"' sh "$kind"
}

fail=0
for kind in rename-usr path-entry; do
  set +e
  run_case "$kind"
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    echo "FAIL $kind (exit $status)"
    fail=1
  else
    echo "PASS $kind"
  fi
done

exit "$fail"
