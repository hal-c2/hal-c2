defmodule HalC2.Codex.LoginWatchTest do
  # `HalC2.Codex.LoginWatch` looks at login files under this test's own homes, on its
  # `:look` alone (its clock's first is an hour away).
  use ExUnit.Case, async: false

  alias HalC2.Codex.LoginWatch
  alias HalC2.Settings

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, Path.join(dir, "mc"))
    start_supervised!(Settings)
    homes = Map.new(~w(codex codex-work), &{&1, Path.join(dir, &1)})
    for {_, home} <- homes, do: File.mkdir_p!(home)
    configure(homes)
    test = self()

    check = fn ids ->
      send(test, {:check, self(), ids})

      receive do
        :finish -> :ok
        :crash -> exit(:crashed)
      end
    end

    %{homes: homes, watch: [interval: :timer.hours(1), check: check]}
  end

  defp configure(homes, work \\ %{}) do
    {_, version} = Settings.get()

    {:ok, _} =
      Settings.put(
        %{
          "providers" => %{"codex" => %{"homePath" => homes["codex"]}},
          "providerInstances" => %{
            "codex-work" =>
              Map.merge(
                %{
                  "driver" => "codex",
                  "enabled" => true,
                  "config" => %{"homePath" => homes["codex-work"]}
                },
                work
              )
          }
        },
        version
      )
  end

  defp sign_in(home, login), do: File.write!(Path.join(home, "auth.json"), login)

  defp look do
    send(LoginWatch, :look)
    :sys.get_state(LoginWatch)
  end

  # Ends the check and waits until the watch has taken its end.
  defp end_check(check, how) do
    :erlang.trace(Process.whereis(LoginWatch), true, [:receive])
    send(check, how)

    if how == :finish,
      do: assert_receive({:trace, _, :receive, {ref, :ok}} when is_reference(ref)),
      else: assert_receive({:trace, _, :receive, {:DOWN, _, _, ^check, :crashed}})

    :erlang.trace(Process.whereis(LoginWatch), false, [:receive])
    assert :sys.get_state(LoginWatch).task == nil
  end

  test "the instance whose login changed is checked, once", %{homes: homes, watch: watch} do
    sign_in(homes["codex"], "one")
    start_supervised!({LoginWatch, watch})
    look()
    refute_received {:check, _, _}

    sign_in(homes["codex-work"], "new")
    look()
    assert_receive {:check, check, ["codex-work"]}
    end_check(check, :finish)
    look()
    refute_received {:check, _, _}

    # Signing out is a change too.
    File.rm!(Path.join(homes["codex"], "auth.json"))
    look()
    assert_receive {:check, _, ["codex"]}
  end

  test "a login that changes during a check is checked after it, and a crash ends one",
       %{homes: homes, watch: watch} do
    start_supervised!({LoginWatch, watch})
    sign_in(homes["codex"], "one")
    look()
    assert_receive {:check, check, ["codex"]}

    sign_in(homes["codex"], "three")
    look()
    refute_received {:check, _, _}
    end_check(check, :crash)
    look()
    assert_receive {:check, _, ["codex"]}
  end

  test "an instance that moved, is off or uses a connected account is left alone",
       %{homes: homes, watch: watch, tmp_dir: dir} do
    start_supervised!({LoginWatch, watch})

    # The other home's login is no change to this one's.
    moved = Path.join(dir, "moved")
    File.mkdir_p!(moved)
    sign_in(moved, "other")
    configure(%{homes | "codex-work" => moved})
    look()
    refute_received {:check, _, _}

    configure(homes, %{"enabled" => false})
    look()
    sign_in(homes["codex-work"], "off")
    look()
    refute_received {:check, _, _}

    configure(homes, %{
      "config" => %{"homePath" => homes["codex-work"], "setupMode" => "managed"}
    })

    look()
    sign_in(homes["codex-work"], "managed")
    look()
    refute_received {:check, _, _}
  end

  # The change is looked at once, so the models read with it were left the old account's.
  test "the models are read also when the limits could not be",
       %{homes: homes, watch: watch} do
    HalC2.Test.Env.put_app(:codex_command, ["/nonexistent/codex"])
    test = self()

    limits =
      spawn_link(fn ->
        Process.register(self(), HalC2.ProviderUsageLimits)
        send(test, :registered)

        receive do
          {:"$gen_call", _from, {:refresh, ["codex"]}} -> exit(:shutdown)
        end
      end)

    assert_receive :registered
    Process.unlink(limits)
    HalC2.Test.CallTrace.calls({HalC2.Codex.Provider, :load, 1}, [[["codex"]]])
    start_supervised!({LoginWatch, Keyword.delete(watch, :check)})
    sign_in(homes["codex"], "one")
    look()
    assert_receive {:trace, _, :call, {_, :load, [["codex"]]}}, HalC2.Test.Wait.ms()
  end

  test "it does not run without an interval", %{watch: watch} do
    assert LoginWatch.start_link(Keyword.put(watch, :interval, false)) == :ignore
  end

  test "an upgrade replaces a check fun of the old code with the default" do
    assert {:ok, %{check: nil}} = LoginWatch.code_change(nil, %{check: fn _ -> :ok end}, [])
  end
end
