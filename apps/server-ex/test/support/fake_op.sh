#!/usr/bin/env bash
# A fake 1Password CLI for the secret provider scenarios (`HalC2.SecretResolver`).
# $FAKE_OP_DIR holds `vault` (lines of "<reference>\t<value>"), `calls.log` (each
# call's arguments, one per line), `locked` (present: every read fails as a locked
# account does) and `gate` (a FIFO: present, each call waits for a line written to it).
dir="${FAKE_OP_DIR:?}"
printf '%s\n' "$*" >>"$dir/calls.log"
if [ -p "$dir/gate" ]; then read -r _ <"$dir/gate"; fi
if [ -e "$dir/locked" ]; then
  echo "[ERROR] You are not currently signed in." >&2
  exit 1
fi
touch "$dir/vault"

lookup() {
  while IFS=$'\t' read -r key value; do
    if [ "$key" = "$1" ]; then
      printf '%s' "$value"
      return 0
    fi
  done <"$dir/vault"
  return 1
}

case " $* " in
*" read "*)
  reference="${*: -1}"
  lookup "$reference" || {
    echo "[ERROR] could not read secret '$reference'" >&2
    exit 1
  }
  ;;
*" inject "*)
  template="$(
    cat
    echo .
  )"
  template="${template%.}"
  while IFS=$'\t' read -r key value; do
    template="${template//"{{ $key }}"/$value}"
  done <"$dir/vault"
  if [[ "$template" == *"{{ op://"* ]]; then
    echo "[ERROR] could not resolve a secret reference" >&2
    exit 1
  fi
  printf '%s' "$template"
  ;;
*)
  echo "unexpected: $*" >&2
  exit 2
  ;;
esac
