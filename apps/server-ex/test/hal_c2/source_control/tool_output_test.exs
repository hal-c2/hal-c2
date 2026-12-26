defmodule HalC2.SourceControl.ToolOutputTest do
  # Swaps the source control CLIs through app env, which every test reads.
  use ExUnit.Case, async: false

  alias HalC2.SourceControl

  @moduletag :tmp_dir

  test "a tool that prints bytes that are not text is reported as valid text", %{tmp_dir: dir} do
    gh = Path.join(dir, "gh")
    File.write!(gh, "#!/bin/sh\nprintf 'bad \\377\\n' >&2\nexit 1\n")
    File.chmod!(gh, 0o755)

    put_app_env(:gh_command, gh)
    missing = Path.join(dir, "missing")
    for exe <- ~w(git jj glab az fj tea), do: put_app_env(:"#{exe}_command", missing)

    {:ok, %{"sourceControlProviders" => providers}} = SourceControl.discover()
    github = Enum.find(providers, &(&1["kind"] == "github"))

    assert %{"status" => "missing", "detail" => %{"_tag" => "Some", "value" => detail}} = github
    assert String.valid?(detail)
    assert detail =~ "bad"
  end

  test "a Bitbucket check stuck waiting its turn is given up and its sign-in left unknown",
       %{tmp_dir: dir} do
    missing = Path.join(dir, "missing")
    for exe <- ~w(git jj gh glab az fj tea), do: put_app_env(:"#{exe}_command", missing)
    put_app_env(:bitbucket_probe_timeout, 100)

    for {name, value} <- [
          {"HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-test-token"},
          {"HAL_C2_BITBUCKET_EMAIL", nil},
          {"HAL_C2_BITBUCKET_API_TOKEN", nil},
          {"HAL_C2_BITBUCKET_API_BASE_URL", "http://127.0.0.1:9/2.0"}
        ],
        do: put_env(name, value)

    # Every turn at the gate is taken by a request that never ends, so the check waits
    # its turn past the probe's own timeout.
    HalC2.Test.Mc.ensure(HalC2.SourceControl.HostGate)
    test = self()

    holders =
      for _ <- 1..4 do
        spawn(fn ->
          HalC2.SourceControl.HostGate.run(
            "bitbucket.org",
            :user,
            fn ->
              send(test, :holding)
              receive do: (:never -> {:answered, :ok})
            end,
            fn -> 0 end
          )
        end)
      end

    on_exit(fn -> Enum.each(holders, &Process.exit(&1, :kill)) end)
    for _ <- holders, do: assert_receive(:holding)

    started = System.monotonic_time(:millisecond)
    {:ok, %{"sourceControlProviders" => providers}} = SourceControl.discover()
    took = System.monotonic_time(:millisecond) - started

    auth = Enum.find(providers, &(&1["kind"] == "bitbucket"))["auth"]
    assert auth["status"] == "unknown"
    assert %{"value" => "Bitbucket access token is configured."} = auth["detail"]
    assert took >= 2_100 and took < 10_000
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  # Puts back what was there, or nothing: a key left set to nil hides a caller's default.
  defp put_app_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end
