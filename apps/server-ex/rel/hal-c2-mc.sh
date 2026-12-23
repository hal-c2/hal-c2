#!/bin/sh
# The HAL-C2 MC @VERSION@ in one file: this script, then the release bundle
# (`mix hal_c2.bundle` appends it). It unpacks the release into the MC's data directory
# and runs bin/hal-c2-service there with the given arguments. Versions the MC upgrades
# itself to are installed in the same place, one of them the version that starts
# (releases/start_erl.data):
#   - The first start with this file moves the MC to its version; every start after that
#     runs whatever version the MC last moved to.
#   - So does the first `install`, unless it is refused: it runs as this file's version, which
#     moves the MC to it once it goes ahead (`HalC2.Service.install/2`,
#     `HalC2.Upgrade.take_start/0`). An `install` after that repairs the service of the
#     version that starts, or with --allow-downgrade moves the MC to this file's again.
#   - Any other command (`status`, `restart`, `pair`, ...) runs the version that starts.
set -eu
# What this unpacks is the MC's own home: nothing other users may read.
umask 077
version="@VERSION@"
erts="@ERTS@"

@DATA_DIR@

root="$hal_c2_data/release"
start_data="$root/releases/start_erl.data"
# Written once the MC moved to this version, by this script or an `install`.
moved="$root/releases/$version.installed"

start=
[ ! -f "$start_data" ] || read -r _ start <"$start_data" || :

move= # the MC to this file's version, before the command runs
own=  # run the command as this file's version, whichever starts
case "${1:-}" in
  -h | --help) ;;
  install)
    [ -f "$moved" ] || own=1
    for arg; do [ "$arg" != --allow-downgrade ] || own=1; done
    ;;
  '' | -*) [ -f "$moved" ] || move=1 ;;
  # hal-c2-service takes a directory as an argument of a start too.
  *) [ ! -d "$1" ] || [ -f "$moved" ] || move=1 ;;
esac
# Nothing is installed yet, so there is no other version to run.
[ -n "$start" ] || move=1

# The version's own launchers go in last, so a version that has them is whole. One that
# another way of installing left without them gets what it lacks.
kept="$root/releases/$version/bin"
if [ ! -d "$kept" ] && [ -n "$move$own" ]; then
  mkdir -p "$hal_c2_data"
  tmp="$(mktemp -d "$hal_c2_data/.release.XXXXXX")"
  tail -n +@PAYLOAD_LINE@ "$0" | tar -xzf - -C "$tmp"
  mkdir -p "$root/bin" "$root/lib" "$root/releases"
  if [ ! -f "$root/releases/COOKIE" ]; then
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n' >"$tmp/COOKIE"
    mv "$tmp/COOKIE" "$root/releases/COOKIE"
  fi
  # Versioned directories never change once written; only missing ones move in, each by
  # rename, and nothing another version uses is replaced.
  for dir in "$tmp"/lib/* "$tmp"/erts-* "$tmp/releases/$version"; do
    target="$root/${dir#"$tmp"/}"
    [ -e "$target" ] || mv "$dir" "$target"
  done
  mv "$tmp/bin" "$kept"
  rm -rf "$tmp"
fi

if [ -n "$move" ]; then
  printf '%s %s\n' "$erts" "$version" >"$start_data.new"
  mv -f "$start_data.new" "$start_data"
  start="$version"
fi

# bin/ is shared by every version here, so it holds the launchers of the one that starts.
# Checked on every run: a move cut off before its launchers went in is finished by the next.
for file in "$root/releases/$start/bin"/*; do
  [ -f "$file" ] || continue
  target="$root/bin/${file##*/}"
  if ! cmp -s "$file" "$target"; then
    cp -p "$file" "$target.new"
    mv -f "$target.new" "$target"
  fi
done
[ -z "$move" ] || : >"$moved"

# bin/hal_c2 runs this version, whatever start_erl.data names.
if [ -n "$own" ]; then
  RELEASE_VSN="$version"
  export RELEASE_VSN
fi
exec "$root/bin/hal-c2-service" "$@"
