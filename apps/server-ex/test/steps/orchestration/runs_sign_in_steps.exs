defmodule HalC2.Steps.Orchestration.RunsSignIn do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.StubProviderAuth

  # A provider's sign-in changing, and signing out, against a run (`HalC2.Orchestration`
  # and `HalC2.ProviderAuth`). The thread's "codex" becomes an instance HAL-C2 signs in
  # (a managed Codex), and `HalC2.Test.StubProviderAuth` stands in for its sign-in.

  @changing "This provider's sign-in is changing. Try again after it finishes."
  @reason "The account server could not be reached."
  @model "gpt-5.4"

  step "the user is signing in to or out of the provider of {string}",
       %{args: [thread]} = context do
    context = signs_in_here(context, [])
    instance = instance(context, thread)
    assert {:ok, %{"phase" => "starting"}} = HalC2.ProviderAuth.start(%{"instanceId" => instance})
    assert_receive {:stub_login, ^instance, _}, 5_000
    context
  end

  step "two instances of a provider share one saved login", context do
    context = signs_in_here(context, hold: true)
    managed("codex_b")
    assert HalC2.ProviderAuth.login_key("codex") == HalC2.ProviderAuth.login_key("codex_b")

    World.named_thread(context, "t2", "demo", %{
      "modelSelection" => %{"instanceId" => "codex_b", "model" => @model}
    })
  end

  step "the user signs out of the first while a turn is starting on the second", context do
    signing_out = Task.async(fn -> HalC2.ProviderAuth.logout(%{"instanceId" => "codex"}) end)
    assert_receive {:stub_logout, "codex", worker}, 5_000
    context = World.dispatch_message(context, "t2", "Hi")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    Map.merge(context, %{signing_out: signing_out, logout_worker: worker})
  end

  step "the second's turn fails with {string}", %{args: [message]} = context do
    World.await_latest_run(context, "t2", "failed")
    World.await_row(World.thread_id(context, "t2"), &(&1["lastError"] == message))
    assert message == @changing
    StubProviderAuth.release(context.logout_worker)
    assert {:ok, _} = Task.await(context.signing_out, 10_000)
    context
  end

  # The real sign-out of a managed Codex (`HalC2.Codex.ChatGpt.logout/2`), with "t2"
  # idle on another instance meanwhile.
  step "the user signs out of the provider instance of {string}",
       %{args: [thread]} = context do
    context = other_instance_session(context)
    auth_services()
    World.put_settings(context, %{"providers" => %{"codex" => %{"setupMode" => "managed"}}})
    assert {:ok, _} = HalC2.ProviderAuth.logout(%{"instanceId" => instance(context, thread)})
    context
  end

  step "sessions on other instances keep running", context do
    {pid, _ref} = context.other_runtime
    assert Process.alive?(pid)
    assert [{^pid, _}] = Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, "t2"))

    assert %{"status" => status} =
             World.state(context, "t2").entities["provider-session"][
               "provider-session:codex_b:#{World.thread_id(context, "t2")}"
             ]

    assert status != "stopped"
    context
  end

  step "the provider of {string} has a sign-out command", %{args: [thread]} = context do
    context = signs_in_here(context, [])
    assert HalC2.ProviderAuth.logout_prompt?(instance(context, thread))
    context
  end

  step "the provider of {string} cannot be signed out", %{args: [thread]} = context do
    context = signs_in_here(context, result: {:error, @reason})
    assert HalC2.ProviderAuth.logout_prompt?(instance(context, thread))
    context
  end

  # It ran on "codex"; "codex_b" is picked in the composer now, and goes with the
  # next message.
  step "{string} last ran on one provider instance and the user has since picked another",
       %{args: [thread]} = context do
    context = World.providers(context)
    context = World.dispatch_message(context, thread, "Hi")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"

    assert %{"providerInstanceId" => "codex"} =
             World.await_latest_run(context, thread, "completed")

    context = signs_in_here(context, [])
    managed("codex_b")
    Map.put(context, :picked, %{"instanceId" => "codex_b", "model" => @model})
  end

  step ~r/^the user sends (?:that|the sign-out) command by itself to "(?<thread>[^"]+)"$/,
       %{args: [thread]} = context do
    extra = if context[:picked], do: %{"modelSelection" => context.picked}, else: %{}
    context = World.dispatch_message(context, thread, "/logout", extra)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"

    Map.merge(context, %{
      thread: thread,
      sent_at: length(World.codex_requests(context, "turn/start"))
    })
  end

  step "the provider instance is signed out and the run completes with {string}",
       %{args: [title]} = context do
    instance = instance(context, context.thread)
    assert_receive {:stub_logout, ^instance, _}, 5_000
    World.await_latest_run(context, context.thread, "completed")

    assert Enum.any?(
             World.entities(context, context.thread, "turn-item"),
             &(&1["type"] == "command_execution" and &1["title"] == title and
                 &1["status"] == "completed")
           ),
           "no completed command titled #{inspect(title)}"

    context
  end

  step "the command is not sent to the agent", context do
    assert length(World.codex_requests(context, "turn/start")) == context.sent_at
    context
  end

  step "the instance {string} last ran on is signed out", %{args: [thread]} = context do
    World.await_latest_run(context, thread, "completed")
    assert_receive {:stub_logout, "codex", _}, 5_000
    refute_received {:stub_logout, "codex_b", _}
    context
  end

  step "the run fails with {string} and the provider's reason", %{args: [title]} = context do
    World.await_latest_run(context, context.thread, "failed")

    error =
      Enum.find(
        World.entities(context, context.thread, "turn-item"),
        &(&1["type"] == "error" and &1["title"] == title)
      )

    assert error != nil, "no error item titled #{inspect(title)}"
    assert error["failure"]["message"] == @reason
    context
  end

  # --- helpers ---------------------------------------------------------------------

  # "codex" signs in here, through the stub (`HalC2.Test.StubProviderAuth.use/1`).
  defp signs_in_here(context, opts) do
    auth_services()
    StubProviderAuth.use(opts)
    World.put_settings(context, %{"providers" => %{"codex" => %{"setupMode" => "managed"}}})
  end

  # Another Codex instance HAL-C2 signs in.
  defp managed(instance) do
    World.merge_settings(%{
      "providerInstances" => %{
        instance => %{
          "driver" => "codex",
          "enabled" => true,
          "config" => %{"setupMode" => "managed"}
        }
      }
    })
  end

  # "t2" on a second Codex instance, idle with its session and runtime.
  defp other_instance_session(context) do
    variable = %{"name" => "FAKE_CODEX_INSTANCE", "value" => "codex_b"}

    World.merge_settings(%{
      "providerInstances" => %{
        "codex_b" => %{"driver" => "codex", "enabled" => true, "environment" => [variable]}
      }
    })

    context =
      World.named_thread(context, "t2", "demo", %{
        "modelSelection" => %{"instanceId" => "codex_b", "model" => @model}
      })

    context = World.dispatch_message(context, "t2", "Hi")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, "t2", "completed")
    assert [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, "t2"))
    Map.put(context, :other_runtime, {pid, Process.monitor(pid)})
  end

  defp instance(context, thread),
    do: get_in(World.thread(context, thread) || %{}, ["modelSelection", "instanceId"]) || "codex"

  defp auth_services do
    Mc.ensure(HalC2.ProviderUsageLimits)

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.ProviderAuth.Registry},
        id: :provider_auth_registry
      )
    )

    Mc.ensure(
      Supervisor.child_spec(
        {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one},
        id: :provider_auth_supervisor
      )
    )
  end
end
