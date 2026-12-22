defmodule HalC2.AntigravityFailoverTest do
  # Two Antigravity runtimes on the PATH, and the first dies as it starts.
  use ExUnit.Case, async: false

  alias HalC2.Acp.Antigravity
  alias HalC2.Test.Env

  @moduletag :tmp_dir
  @died {:shutdown, {:exited, 1, "gone"}}

  setup %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)
    {exe, harness} = Antigravity.names()

    paths =
      for name <- ["one", "two"] do
        File.mkdir_p!(Path.join(dir, name))
        for file <- [exe, harness], do: runnable(Path.join([dir, name, file]))
        Path.join([dir, name, exe])
      end

    dirs = Enum.map(paths, &Path.dirname/1)
    Env.put_system("PATH", Enum.join(dirs ++ [System.get_env("PATH")], ":"))
    HalC2.ProviderCli.forget()
    {:ok, paths: paths}
  end

  test "two starts of a runtime that dies both go on to the next", %{paths: [first, second]} do
    [one, other] = for _ <- 1..2, do: Antigravity.starting("antigravity", [first])
    assert {:ok, %{executable: ^first}} = Antigravity.resolve(nil)

    assert Antigravity.failover(one, @died) == :next
    assert {:ok, %{executable: ^second}} = Antigravity.resolve(nil)
    assert Antigravity.failover(other, @died) == :next

    last = Antigravity.starting("antigravity", [second])
    assert Antigravity.failover(last, @died) == :none
  end

  test "the end of a runtime replaced as it started is not held against the new file",
       %{paths: [first, _second]} do
    started = Antigravity.starting("antigravity", [first])
    runnable(first <> ".new")
    File.rename!(first <> ".new", first)

    assert Antigravity.failover(started, @died) == :next
    assert {:ok, %{executable: ^first}} = Antigravity.resolve(nil)
  end

  defp runnable(path) do
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
  end
end
