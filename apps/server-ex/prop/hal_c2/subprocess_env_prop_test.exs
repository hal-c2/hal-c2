defmodule HalC2.SubprocessEnvPropTest do
  @moduledoc """
  The laws of `HalC2.Subprocess.Env` over any environment, with a release and without:
  a program is told of no repository unless its caller names one, the user's other
  settings reach it unchanged, what the caller gives wins, and `overlay/3` leads to the
  same environment as `clean/2`. Pure functions, plain `forall`s.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Subprocess.Env

  @root "/opt/hal-c2/release"

  # Written out here: the list under test cannot vouch for itself. What
  # `git rev-parse --local-env-vars` names, less its settings, plus GIT_NAMESPACE.
  @repository ~w(GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
                 GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE GIT_PREFIX
                 GIT_GRAFT_FILE GIT_SHALLOW_FILE GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE)
  # The user's own, whatever they hold.
  @settings ~w(GIT_AUTHOR_NAME GIT_AUTHOR_DATE GIT_COMMITTER_EMAIL GIT_SSH_COMMAND GIT_ASKPASS
               GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_GLOBAL GIT_EDITOR
               GIT_TERMINAL_PROMPT GIT_TRACE GIT_DIRECTORY HOME LANG)
  # What a release exports or rewrites, next to them.
  @release ~w(RELEASE_ROOT RELEASE_COOKIE ROOTDIR BINDIR MIX_HOME ERL_AFLAGS PATH
              ELIXIR_ERL_OPTIONS)
  # Flags the release boots with, and the user's next to them.
  @boot_flags [
    "-proto_dist inet_tls",
    "-ssl_dist_optfile /d/ssl_dist.conf",
    "-shutdown_time 120000",
    "+zhft 5000"
  ]
  @user_flags ["+sbwt none", "-shutdown_time 5", "-kernel shell_history enabled", "+zhft 50001"]

  property "a program is told of no repository, and keeps every other setting",
    numtests: HalC2.Prop.numtests(200) do
    forall [env, root] <- [environment(), root()] do
      cleaned = Env.clean(env, root)

      (Map.take(cleaned, @repository) == %{} and
         Map.take(cleaned, @settings) == Map.take(env, @settings) and
         (root != nil or cleaned == Map.drop(env, @repository)))
      |> when_fail(IO.inspect({env, root, cleaned}, label: "env, root, cleaned"))
    end
  end

  property "an overlay on the MC's environment is the caller's entries on the cleaned one",
    numtests: HalC2.Prop.numtests(200) do
    forall {env, caller, root} <- {environment(), environment(), root()} do
      overlay = Env.overlay(caller, env, root)

      (spawned(env, overlay) == env |> Env.clean(root) |> spawned(caller) and
         Enum.uniq_by(overlay, &elem(&1, 0)) == overlay)
      |> when_fail(IO.inspect({env, caller, root, overlay}, label: "env, caller, root, overlay"))
    end
  end

  property "the user's Erlang flags reach a program in their order, and none of the release's",
    numtests: HalC2.Prop.numtests(200) do
    forall flags <- list(oneof(@boot_flags ++ @user_flags)) do
      theirs = Enum.filter(flags, &(&1 in @user_flags))
      cleaned = Env.clean(%{"ELIXIR_ERL_OPTIONS" => Enum.join(flags, " ")}, @root)

      (cleaned |> Map.get("ELIXIR_ERL_OPTIONS", "") |> String.split() ==
         Enum.flat_map(theirs, &String.split/1))
      |> when_fail(IO.inspect({flags, cleaned}, label: "flags, cleaned"))
    end
  end

  # What a program gets from the spawn APIs: `entries` on top of `env`, a blank entry
  # unsetting. A blank variable left in place is a value to git and unset to the rest.
  defp spawned(env, entries) do
    entries
    |> Enum.reduce(env, fn
      {name, ""}, env -> Map.delete(env, name)
      {name, value}, env -> Map.put(env, name, value)
    end)
    |> Map.reject(fn {name, value} -> value == "" and name not in @repository end)
  end

  defp root, do: oneof([nil, @root])

  defp environment do
    let entries <- list({oneof(@repository ++ @settings ++ @release), content()}) do
      Map.new(entries)
    end
  end

  defp content do
    oneof([
      "",
      "1",
      "/elsewhere/.git",
      "#{@root}/bin",
      "#{@root}/bin:/usr/bin",
      "--flag #{@root}/lib"
    ])
  end
end
