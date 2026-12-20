defmodule HalC2.Subprocess.Priority do
  @moduledoc """
  Agent programs start at an absolute nice of #{10}, below the user's own work, whatever
  priority the MC itself has (hal-c2/hal-c2#1481). A terminal that ananicy raises to −4
  would otherwise hand −4 to every agent and everything it starts.

  The nice is set in the program's own exec chain, not computed in the MC: the process
  that forks the program (Exile's spawner, erl_child_setup) may not share the MC's
  current nice, since a renice reaches only the threads it names. `wrap/1` puts a `sh`
  in front of the program that reads its inherited nice with `ps` and execs `nice` by
  the difference, so the program keeps the pid it was started with. A nice already at
  or past #{10} is left alone; one `ps` cannot read counts as 0, and with no `nice` on
  `PATH` the program starts at the inherited nice rather than not at all.

  A program the spawner could not exec still reads as one that could not be
  started: the prelude checks that first, and reports it the way Exile's spawner
  does (its line on stderr, exit 125), since a failed `exec` would otherwise end
  the shell with `nice`'s or `sh`'s own report, which no caller recognises. A
  missing program, one that is not an executable file, and a script whose
  interpreter is gone (or whose interpreter's is) all fail this way. Through `env`, as
  a command (`env -u`, how adapters take an inherited variable away) or a script's
  `#!/usr/bin/env node` or `#!/usr/bin/env -S node --flag`, the check is of the program
  `env` runs: `env` failing to exec it would exit 127 with its own report
  (hal-c2/hal-c2#2794). A program that passes and still cannot be exec'd, such as an
  ELF file whose loader is missing, ends the same way when the shell's own `exec`
  fails, also behind `nice`, which execs a shell with the same trap rather than the
  program (hal-c2/hal-c2#2930). In an agent sandbox the prelude sees only the
  sandbox's driver, so each driver runs the same check inside, before the agent
  (`checked/1`, hal-c2/hal-c2#2887).

  On Linux the prelude also raises the program's `oom_score_adj` to #{800} (upstream
  #17662), which anyone may raise: when the whole machine runs out of memory the kernel
  kills an agent before the MC. Where there is no `/proc` it is left as it was.

  `config :hal_c2, :agent_nice_probe` replaces the `ps` call (tests: a fixed inherited
  nice, as an MC raised above the test runner's own would have).
  """

  @agent_nice 10
  @agent_oom_score 800
  @probe "ps -o nice= -p $$"

  @doc """
  What to tell the user when the program of provider `label` could not be started:
  where its binary is set. For a failure that is the spawner's report (`not_started?/1`).
  """
  @spec binary_hint(String.t()) :: String.t()
  def binary_hint(label),
    do:
      "Check Settings → Providers → #{label} → Binary path on the server. " <>
        "Make sure the configured executable exists and can be run."

  @doc """
  Whether `reason`, how a JSON-RPC program ended (`HalC2.JsonRpc.Connection`), is the
  spawner's exit 125: the program could not be exec'd, which no program of ours exits with
  by itself.
  """
  @spec not_started?(term) :: boolean
  def not_started?(%{"exitCode" => 125}), do: true
  def not_started?(_reason), do: false

  @doc "The nice every agent program starts at."
  @spec agent_nice() :: integer
  def agent_nice, do: @agent_nice

  @doc "`cmd` started at nice #{@agent_nice}, through the same pid. Unchanged on Windows."
  @spec wrap([String.t()]) :: [String.t()]
  def wrap(cmd) do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} -> cmd
      _ -> ["sh", "-c", script(), "agent-nice" | cmd]
    end
  end

  @doc """
  `argv` behind the start check alone, with no change of nice: how a sandbox driver
  (`HalC2.AgentSandbox`) runs the agent inside its sandbox, where `wrap/1`'s check sees
  only the driver. A program that cannot start there ends the same way, with the
  spawner's line and exit 125, which every driver passes on.
  """
  @spec checked([String.t()]) :: [String.t()]
  def checked(argv), do: ["/bin/sh", "-c", start_check() <> ~s(exec "$@"\n), "agent-start" | argv]

  # The spawner's report that the program `$c` could not be started.
  @not_started ~S"""
  not_started() {
    printf '%s\n' "[spawner] execvp(): failed: cannot start '$c'" >&2
    exit 125
  }
  """

  # A program that passed and still cannot be exec'd (an ELF file whose loader is
  # missing) ends the same way: a failed `exec` ends the shell, which runs this trap,
  # or with bash's `execfail` returns, and the script's end runs it. A started
  # program has no trap, and a subshell or `&` job none either.
  @exec_guard ~S"""
  shopt -s execfail 2>/dev/null
  trap not_started EXIT
  """

  # `nice` execs the program itself, so its failed exec would end as `nice`'s own 127,
  # which a program's own 127 cannot be told from: it execs a shell with the same trap
  # instead, `$c` as its first argument, which execs the program (hal-c2/hal-c2#2930).
  @under_nice "c=$1; shift\n" <> @not_started <> @exec_guard <> ~s(exec "$@"\n)

  @doc """
  The shell text that checks the program `"$@"` would exec, and when it cannot be
  started reports it as the spawner does and exits 125. It ends with `"$@"` unchanged,
  and with a trap that reports a failed `exec` the same way: what follows it ends in
  the program's `exec`, and exits no other way.
  """
  @spec start_check() :: String.t()
  def start_check do
    ~S"""
    # The program `env` runs, past the options that set its environment (`env -u`, as
    # adapters take an inherited variable away) and the words `-S` splits its string
    # into (`#!/usr/bin/env -S node --flag`), else `env` itself: for an option this
    # does not know, a split string with quotes, escapes or variables, a PATH it sets
    # (which would look the program up elsewhere), or none left to run.
    through_env() {
      case $1 in env|*/env) ;; *) printf '%s' "$1"; return ;; esac
      e=$1; shift
      while [ $# -gt 0 ]; do
        case $1 in
          --) shift; break ;;
          -u|--unset) [ $# -gt 1 ] || { printf '%s' "$e"; return; }; shift 2 ;;
          -u?*|--unset=*|-i|--ignore-environment|-) shift ;;
          -S|--split-string)
            [ $# -gt 1 ] || { printf '%s' "$e"; return; }
            case $2 in *[\\\"\'$]*) printf '%s' "$e"; return ;; esac
            s=$2; shift 2; set -f; set -- $s "$@" ;;
          -S?*|--split-string=*) s=${1#-S}; s=${s#--split-string=}; shift; set -- -S "$s" "$@" ;;
          -*|PATH=*) printf '%s' "$e"; return ;;
          *=*) shift ;;
          *) break ;;
        esac
      done
      printf '%s' "${1-$e}"
    }
    # Where execvp finds `$1`, if anywhere: looked up on PATH the way it looks,
    # since `command -v` would name a builtin or a function instead, which no
    # `exec` runs. An empty entry is the current directory, and an unset PATH the
    # usual default.
    resolve() (
      case $1 in
        */*) printf '%s' "$1" ;;
        *)
          path=${PATH-/bin:/usr/bin}; IFS=:
          for d in $path; do
            if [ -z "$d" ]; then d=.; fi
            if [ -f "$d/$1" ] && [ -x "$d/$1" ]; then printf '%s' "$d/$1"; break; fi
          done
          ;;
      esac
    )
    # Whether `$1` can be exec'd: an executable file and, for a script, an
    # interpreter after `#!` that is there to run (the kernel looks a bare name up
    # beside its caller, as `[ -x ]` does), itself checked the same way, or when that
    # is `env`, the program it runs. `$2` bounds how many scripts deep that goes.
    startable() (
      n=$2
      p=$(resolve "$1")
      [ -n "$p" ] && [ -f "$p" ] && [ -x "$p" ] || exit 1
      line=
      IFS= read -r line < "$p" 2>/dev/null
      case $line in '#!'*) ;; *) exit 0 ;; esac
      set -f; set -- ${line#'#!'}
      [ $# -gt 0 ] && [ -f "$1" ] && [ -x "$1" ] || exit 1
      r=$(through_env "$@")
      [ "$n" -le 0 ] || startable "$r" $((n - 1))
    )
    """ <>
      @not_started <>
      ~S"""
      c=$(through_env "$@")
      startable "$c" 4 || not_started
      """ <> @exec_guard
  end

  defp script do
    probe = Application.get_env(:hal_c2, :agent_nice_probe, @probe)
    guarded = "'" <> String.replace(@under_nice, "'", ~S('\'')) <> "'"

    start_check() <>
      """
      { echo #{@agent_oom_score} >/proc/self/oom_score_adj; } 2>/dev/null
      n=$({ #{probe} | tr -d ' '; } 2>/dev/null)
      case $n in ''|-|*[!0-9-]*) n=0 ;; esac
      d=$((#{@agent_nice} - n))
      if [ "$d" -gt 0 ] && command -v nice >/dev/null 2>&1; then
        exec nice -n "$d" /bin/sh -c #{guarded} agent-nice "$c" "$@"
      fi
      exec "$@"
      """
  end
end
