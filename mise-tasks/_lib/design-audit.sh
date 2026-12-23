# shellcheck shell=bash
# Sourced (not a task: it is not executable) by desktop:audit and
# mobile:audit, from the app's directory: Ljós's design audit of a shell at
# each place in audit/places, several at a time.
#
#   design_audit PACKAGE BINARY [--audit options]...
#
# With an --action or a --shell among the options it is that one place;
# otherwise every place, each with the options added. Each runs in a home of
# its own, past the first-run wizard unless the place says --first-run, and
# with no MC but its own (--load) or one the options name. `--shell DIR`
# (from the checkout's root) runs a copy of that directory's shell.qml as the
# user's, so nothing is written beside the original.
#
# A place passes only when its audit printed its summary: a program that ends
# without one audited nothing, whatever it exits with. The program itself
# refuses to audit a place its actions did not reach.
#
# HAL_C2_AUDIT_JOBS is how many run at a time (half the processors, at most
# 4); HAL_C2_AUDIT_TIMEOUT the seconds one may take (180).

# One place: `audit_place HOME OPTION...`.
audit_place() {
  local home="$1" first_run='' shell='' args=()
  shift
  while (($#)); do
    case "$1" in
      --first-run) first_run=1 ;;
      --shell)
        shell="$2"
        shift
        ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  local config="$home/config/shell"
  # `|| return`: a caller that takes the exit code turns off `set -e` here.
  mkdir -p "$config" || return 2
  if [[ -n "$shell" ]]; then
    # Under its own name, so audit/allow can say `glass/shell.qml`.
    config="$home/$(basename "$shell")"
    cp -R "../../$shell" "$config" || return 2
    args+=(--config-dir "$config")
  fi
  [[ -n "$first_run" ]] ||
    echo '{"onboardingCompletedAt":"2026-01-01T00:00:00.000Z"}' >"$config/preferences.json" || return 2
  local limit=()
  # macOS has no timeout(1) of its own.
  ! command -v timeout >/dev/null || limit=(timeout "${HAL_C2_AUDIT_TIMEOUT:-180}")
  env -u HAL_C2_MC_ORIGIN -u HAL_C2_MC_TOKEN ${limit[@]+"${limit[@]}"} "$audit_shell" \
    --audit --home-dir "$home" --allow audit/allow ${args[@]+"${args[@]}"}
}

design_audit() {
  local package="$1" binary="$2" cargo=(mise exec -- cargo)
  shift 2
  # CI has the toolchain on its path and no mise.
  [[ -z "${CI:-}" ]] || cargo=(cargo)
  audit_scratch="$(mktemp -d "${TMPDIR:-/tmp}/hal-c2-audit.XXXXXX")"
  trap 'rm -rf "$audit_scratch"' EXIT
  # HAL_C2_AUDIT_BINARY is a shell built already.
  audit_shell="${HAL_C2_AUDIT_BINARY:-}"
  if [[ -z "$audit_shell" ]]; then
    audit_shell="$("${cargo[@]}" build --release -q -p "$package" --bin "$binary" --message-format=json-render-diagnostics |
      grep -o '"executable":"[^"]*"' | tail -n 1 | cut -d '"' -f 4)"
  fi
  if [[ ! -x "$audit_shell" ]]; then
    echo "no $binary to audit with: '$audit_shell' is not a program" >&2
    return 2
  fi

  local audited='^[0-9]+ error\(s\), .* at [0-9]+ point\(s\)'
  [[ " $* " != *" --json "* ]] || audited='^[[{]'

  if [[ " $* " == *" --action"* || " $* " == *" --shell "* ]]; then
    local code=0
    # The audit's exit code, tee having none of its own to give.
    audit_place "$audit_scratch/home" "$@" | tee "$audit_scratch/home.log" || code=$?
    if ((code < 2)) && ! grep -qE "$audited" "$audit_scratch/home.log"; then
      echo "did not run: exit $code, and no audit" >&2
      code=2
    fi
    return "$code"
  fi

  local jobs="${HAL_C2_AUDIT_JOBS:-}" line places=() pids=() words i failed=() unrun=0
  if [[ -z "$jobs" ]]; then
    jobs=$(($(getconf _NPROCESSORS_ONLN) / 2))
    jobs=$((jobs > 4 ? 4 : jobs < 1 ? 1 : jobs))
  fi
  while IFS= read -r line; do
    [[ -z "${line// /}" || "$line" == \#* ]] || places+=("$line")
  done <audit/places
  for i in "${!places[@]}"; do
    # The pool: a new place starts when one of the running ones ends.
    while (($(jobs -pr | wc -l) >= jobs)); do sleep 0.1; done
    # A place is words quoted as the shell's, of which nothing is run.
    words=()
    while IFS= read -r line; do words+=("$line"); done < <(xargs printf '%s\n' <<<"${places[i]}")
    audit_place "$audit_scratch/$i" "${words[@]}" "$@" >"$audit_scratch/$i.log" 2>&1 &
    pids[i]=$!
  done
  for i in "${!places[@]}"; do
    local code=0
    wait "${pids[i]}" || code=$?
    echo "== ${places[i]}"
    cat "$audit_scratch/$i.log"
    if ((code < 2)) && ! grep -qE "$audited" "$audit_scratch/$i.log"; then
      code="$code, and no audit"
    fi
    case "$code" in
      0 | 1) ;;
      *) unrun=$((unrun + 1)) ;;
    esac
    case "$code" in
      0) ;;
      124) failed+=("${places[i]} (took over ${HAL_C2_AUDIT_TIMEOUT:-180} s)") ;;
      1) failed+=("${places[i]}") ;;
      *) failed+=("${places[i]} (did not run: exit $code)") ;;
    esac
  done
  # A line of audit/allow that no place needed is done: say so, so the list
  # gets shorter as the fixes land. Options can leave its rule or look out,
  # and so can a place that did not run.
  if (($# == 0 && unrun == 0)); then
    while read -r line; do
      grep -qxE "allowed: [0-9]+ ${line//./\\.}" "$audit_scratch"/*.log ||
        echo "audit/allow no longer needs: $line"
    done < <(sed -E 's/[[:space:]]*#.*//; /^[[:space:]]*$/d' audit/allow | tr -s '[:blank:]' ' ')
  fi
  if ((${#failed[@]})); then
    printf '\n%s of %s places failed:\n' "${#failed[@]}" "${#places[@]}" >&2
    printf '  %s\n' "${failed[@]}" >&2
    return 1
  fi
  echo "${#places[@]} places, no errors that audit/allow does not name"
}
