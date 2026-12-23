defmodule HalC2.ProviderAuthTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.Wait

  @moduletag :tmp_dir
  @fake_acp Path.expand("../support/fake_acp.py", __DIR__)

  setup %{tmp_dir: dir} do
    auth_file = Path.join(dir, "signed-in")
    Application.put_env(:hal_c2, :home, dir)
    fake = ["python3", "-u", @fake_acp]
    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => fake, "cursor" => fake})
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)
    start_supervised!(HalC2.Settings)

    # The agent reads where to keep its sign-in from the instance's environment.
    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            "opencode" => %{
              "driver" => "opencode",
              "enabled" => true,
              "environment" => [%{"name" => "FAKE_AUTH_FILE", "value" => auth_file}]
            },
            "cursor" => %{
              "driver" => "cursor",
              "enabled" => true,
              "environment" => [%{"name" => "FAKE_AUTH_FILE", "value" => auth_file}]
            }
          }
        },
        0
      )

    start_supervised!({Registry, keys: :unique, name: HalC2.ProviderAuth.Registry})

    start_supervised!(
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
    )

    {:ok, _} = HalC2.ProviderAuth.subscribe("opencode", self())
    assert_receive {:hal_c2_provider_auth, "opencode", %{"methods" => methods}}, Wait.ms()

    assert [%{"id" => "browser", "type" => "agent"}, %{"id" => "cli", "type" => "terminal"}] =
             methods

    HalC2.Acp.forget("opencode")
    on_exit(fn -> HalC2.Acp.forget("opencode") end)
    %{auth_file: auth_file}
  end

  # Review of #1322: every MC's own token was the one owner "local", so the local tools
  # of two MCs in a cluster could answer and see each other's sign-ins.
  test "a client is a different owner on each MC of a cluster" do
    alias HalC2.ProviderAuth
    assert ProviderAuth.owner(nil) == ProviderAuth.owner(nil, node())
    refute ProviderAuth.owner(nil, :a@host) == ProviderAuth.owner(nil, :b@host)
    refute ProviderAuth.owner("s1", :a@host) == ProviderAuth.owner("s1", :b@host)
    refute ProviderAuth.owner(nil, :a@host) == ProviderAuth.owner("own-token", :a@host)
  end

  # A socket's unsubscribe can arrive after the test's registry has stopped (scenario teardown).
  test "unsubscribing once the registry has stopped is a no-op" do
    stop_supervised!(HalC2.ProviderAuth.Registry)

    assert :ok = HalC2.ProviderAuth.unsubscribe("opencode", self())
  end

  # Review of #3794: ending a sign-in waits for its agent to stop, longer than these
  # questions wait, and a turn then started on a login that was going away.
  test "a sign-in process too busy to answer counts as changing" do
    [{server, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, "opencode")
    refute HalC2.ProviderAuth.changing?("opencode")
    :ok = :sys.suspend(server)

    assert [true, true] =
             [&HalC2.ProviderAuth.changing?/1, &HalC2.ProviderAuth.signing_in?/1]
             |> Enum.map(&Task.async(fn -> &1.("opencode") end))
             |> Task.await_many(15_000)

    :ok = :sys.resume(server)
    refute HalC2.ProviderAuth.changing?("opencode")
  end

  # The provider list says whether the agent is signed in, probing it when needed.
  defp auth_status do
    :ok = HalC2.Settings.watch(self())
    flush_provider_changes()
    HalC2.Acp.entry("opencode")
    await_probed()["auth"]["status"]
  end

  # A change announced by a read the setup started can arrive before this probe's; the
  # probe has finished once the agent offers its sign-in methods.
  defp await_probed do
    assert_receive {:hal_c2_providers_changed, _}, Wait.ms()
    entry = HalC2.Acp.entry("opencode")
    if entry["setup"]["canAuthenticate"], do: entry, else: await_probed()
  end

  test "an agent method signs in after the user opens its URL", %{auth_file: auth_file} do
    assert auth_status() == "unauthenticated"

    {:ok, %{"phase" => "starting", "flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "browser"})

    interaction = await_phase("waiting")["interaction"]

    assert %{"type" => "browser", "id" => "e1", "url" => "https://example.com/login"} =
             interaction

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => "e1",
        "response" => %{"type" => "browser", "action" => "accept"}
      })

    await_phase("succeeded")
    assert File.exists?(auth_file)
    assert auth_status() == "authenticated"
  end

  test "a terminal method runs the login command the user types into", %{auth_file: auth_file} do
    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "cli"})

    await_output("Paste code")

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => "terminal",
        "response" => %{"type" => "terminal", "data" => "ok\n"}
      })

    await_phase("succeeded")
    assert File.exists?(auth_file)
  end

  test "a declined URL fails the sign-in; a cancelled one stops it" do
    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "browser"})

    await_phase("waiting")

    {:ok, _} =
      HalC2.ProviderAuth.respond(%{
        "instanceId" => "opencode",
        "flowId" => flow,
        "interactionId" => "e1",
        "response" => %{"type" => "browser", "action" => "decline"}
      })

    # The agent's own reason follows the MC's message (upstream #30295).
    assert await_phase("failed")["message"] ==
             "The ACP agent could not complete sign-in. declined."

    {:ok, %{"flowId" => flow}} =
      HalC2.ProviderAuth.start(%{"instanceId" => "opencode", "methodId" => "cli"})

    await_output("Paste code")

    assert {:ok, %{"phase" => "cancelled"}} =
             HalC2.ProviderAuth.cancel(%{"instanceId" => "opencode", "flowId" => flow})
  end

  # Review of #1284: Cursor's own words skipped the redaction, the sign-in-secret
  # suppression and the length limit every other agent's reason gets.
  describe "Cursor's sign-in failure" do
    defp cursor_declines(auth_file, reason) do
      File.write!(auth_file <> ".decline", reason)
      {:ok, _} = HalC2.ProviderAuth.subscribe("cursor", self())
      assert_receive {:hal_c2_provider_auth, "cursor", %{"methods" => _}}, Wait.ms()

      {:ok, %{"flowId" => flow}} =
        HalC2.ProviderAuth.start(%{"instanceId" => "cursor", "methodId" => "browser"})

      await_phase("waiting")

      {:ok, _} =
        HalC2.ProviderAuth.respond(%{
          "instanceId" => "cursor",
          "flowId" => flow,
          "interactionId" => "e1",
          "response" => %{"type" => "browser", "action" => "decline"}
        })

      state = await_failed()
      HalC2.Acp.forget("cursor")
      state["message"]
    end

    defp await_failed do
      receive do
        {:hal_c2_provider_auth, _, %{"phase" => "failed"} = state} -> state
        {:hal_c2_provider_auth, _, _} -> await_failed()
      after
        Wait.ms() -> flunk("no failed state")
      end
    end

    test "keeps its own wording, cut to the length limit", %{auth_file: auth_file} do
      text = "A paid Cursor plan is needed. " <> String.duplicate("x", 800)
      message = cursor_declines(auth_file, text)
      assert message =~ "A paid Cursor plan is needed."
      assert String.length(message) <= 500
    end

    test "leaves out a sign-in address or device code", %{auth_file: auth_file} do
      message = cursor_declines(auth_file, "Open https://cursor.com/loginDeepControl?code=1 now")
      assert message == "The ACP agent could not complete sign-in."
    end

    test "redacts credentials", %{auth_file: auth_file} do
      message =
        cursor_declines(auth_file, "Rejected: Authorization: Bearer abcdefghijklmnop1234567890")

      refute message =~ "abcdefghijklmnop1234567890"
    end
  end

  defp flush_provider_changes do
    receive do
      {:hal_c2_providers_changed, _} -> flush_provider_changes()
    after
      0 -> :ok
    end
  end

  defp await_phase(phase) do
    receive do
      {:hal_c2_provider_auth, _, %{"phase" => ^phase} = state} ->
        state

      {:hal_c2_provider_auth, _, %{"phase" => "failed"} = state} ->
        flunk("failed: #{state["message"]}")

      {:hal_c2_provider_auth, _, _} ->
        await_phase(phase)
    after
      Wait.ms() -> flunk("no #{phase} state")
    end
  end

  defp await_output(text) do
    receive do
      {:hal_c2_provider_auth, _, %{"interaction" => %{"type" => "terminal", "output" => output}}} ->
        if output =~ text, do: :ok, else: await_output(text)

      {:hal_c2_provider_auth, _, _} ->
        await_output(text)
    after
      Wait.ms() -> flunk("no terminal output #{inspect(text)}")
    end
  end
end
