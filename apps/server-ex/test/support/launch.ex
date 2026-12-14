defmodule HalC2.Test.Launch do
  @moduledoc """
  An MC started by a service manager or a desktop launcher (mc-startup.feature):
  `context.launch` is `%{env: env, opts: opts}`, the environment the launcher gave it
  and the options for `HalC2.LoginShell.changes/2`. Its login shell is always a fake
  one the scenario wrote: the developer's own never runs.
  """

  @doc """
  The environment the MC runs with once boot read its login shell, as
  `HalC2.LoginShell.install/0` sets it, without touching the test VM's own.
  """
  def boot(%{env: env, opts: opts}) do
    Map.merge(env, Map.new(HalC2.LoginShell.changes(env, opts)))
  end

  @doc "Runs `command` with `sh -c` in exactly `env`, as a program the MC starts: `{output, status}`."
  def run(env, command) do
    pairs = for {name, value} <- env, do: "#{name}=#{value}"
    System.cmd("/usr/bin/env", ["-i"] ++ pairs ++ ["sh", "-c", command], stderr_to_stdout: true)
  end
end
