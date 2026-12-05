defmodule HalC2.Steps.Plugins.WebPush do
  @moduledoc """
  Steps for `features/plugins/web-push.feature`, on the real package in the
  repository's `plugins/web-push`, copied into the MC's plugins directory as a
  user would install it.

  The phone is a paired client session (`context.clients["phone"]`) whose endpoint
  is a loopback stand-in for its distributor (`HalC2.Test.PushPhone`,
  `context.phone`), registered over `hal-c2.registerPush` as in
  `features/mobile/notifications.feature` — whose "an agent finishes" steps these
  scenarios share. "The phone is pushed" is what the endpoint accepted, decrypted,
  once the core has handed its alert event out (`HalC2.Push.drain/0`) and the
  plugin's deliveries have drained.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, Push, StreamState}
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.{Mc, PushPhone}
  alias HalC2.Test.Mc.World

  @id "web-push"
  @package Path.expand("../../../../../plugins/web-push", __DIR__)

  # --- background -----------------------------------------------------------------------

  step "an MC running the web-push plugin", context do
    Mc.ensure(PushPhone)
    PushPhone.stand_in_delivery()

    {:ok, access, _, _} =
      HalC2.Auth.exchange(HalC2.Auth.create_pairing_token(context.mc.store), %{
        "label" => "Phone"
      })

    {:ok, ticket, _} = HalC2.Auth.issue_ticket(access)

    context =
      context
      |> Map.merge(%{mc_name: "My MacBook", push: %{}, distributor: "ntfy"})
      |> World.put_client("phone", Mc.connect(context.mc, "wsTicket=#{ticket}"))
      |> World.create_project("shop")

    install(context) |> enable()
  end

  step "a phone registered for push", context do
    Mc.ensure(PushPhone.service())
    context = Map.put_new_lazy(context, :phone, fn -> PushPhone.start("/ntfy/up-phone") end)
    register(context)
  end

  step "the phone registered for push before the web-push plugin was enabled", context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => @id})
    context = %{context | phone: PushPhone.start("/ntfy/up-before")}
    context |> register() |> enable()
  end

  step "the web-push plugin is off", context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => @id})
    context
  end

  step("the phone registers for push again", context, do: register(context))

  step "the registration is accepted", context do
    # `register/1` asserted the call's answer; the MC kept the registration.
    assert map_size(Push.registrations()) == 1
    context
  end

  step "the web-push plugin's alerts flow is on", context do
    Mc.ensure(HalC2.Flows.Supervisor)
    id = "plugin:#{@id}:alerts"

    # The flow is materialised as flows boot; wait for it on the flows stream.
    World.await_stream(Flows.index(), fn state ->
      Map.has_key?(StreamState.get(state, "flow"), id)
    end)

    {_, context} = World.call!(context, "flow.setEnabled", %{"flowId" => id, "enabled" => true})
    context
  end

  step "a flow that is on and starts on an alert", context do
    Mc.ensure(HalC2.Flows.Supervisor)

    {%{"flowId" => id}, context} =
      World.call!(context, "flow.create", %{"name" => "Heard alerts"})

    {%{"nodeId" => _trigger}, context} =
      World.call!(context, "flow.node.add", %{
        "flowId" => id,
        "type" => "trigger.alert",
        "position" => %{"x" => 0, "y" => 0},
        "config" => %{}
      })

    {_, context} = World.call!(context, "flow.setEnabled", %{"flowId" => id, "enabled" => true})
    Map.put(context, :heard_flow, id)
  end

  # The upgrade file's background (features/plugins/web-push-upgrade.feature):
  # a paired phone registered with the core alone, no plugin anywhere yet.
  step "a phone registered for push with an MC that still sent push itself", context do
    Mc.ensure(PushPhone)
    PushPhone.stand_in_delivery()

    {:ok, access, _, _} =
      HalC2.Auth.exchange(HalC2.Auth.create_pairing_token(context.mc.store), %{
        "label" => "Phone"
      })

    {:ok, ticket, _} = HalC2.Auth.issue_ticket(access)

    context
    |> Map.merge(%{mc_name: "My MacBook", push: %{}, distributor: "ntfy"})
    |> World.put_client("phone", Mc.connect(context.mc, "wsTicket=#{ticket}"))
    |> World.create_project("shop")
    |> Map.put(:phone, PushPhone.start("/ntfy/up-phone"))
    |> register()
  end

  # A start's plugin half: the host scans, finds the bundled package the update
  # shipped (nothing of the user's replaces it), and runs its migration over
  # what the old MC left — here, the phone's registration.
  step "the MC is updated and starts again", context do
    context |> Fixtures.ensure() |> Fixtures.rescan()
  end

  step "the user was never asked to approve the web-push plugin", context do
    assert %{"status" => "running", "source" => "bundled"} = Fixtures.entry(@id)
    assert HalC2.Plugins.granted(@id) == ["push:deliver"]
    context
  end

  step "the phone's endpoint answers that it is gone", context do
    PushPhone.answer(context.phone, [410])
    context
  end

  # --- outcomes --------------------------------------------------------------------------

  step "the phone is pushed an alert for {string}", %{args: [title]} = context do
    :ok = drain()
    assert Enum.any?(PushPhone.alerts(context.phone), &(&1["title"] == title))
    context
  end

  step "the phone is pushed one alert for {string}", %{args: [title]} = context do
    :ok = drain()
    await_flow(context, "plugin:#{@id}:alerts")
    :ok = drain()
    assert [%{"title" => ^title}] = PushPhone.alerts(context.phone)
    context
  end

  step "the phone is pushed nothing", context do
    :ok = drain()
    assert PushPhone.requests(context.phone) == []
    context
  end

  step "that flow has run with the alert for {string}", %{args: [title]} = context do
    runs = await_flow(context, context.heard_flow)
    assert Enum.any?(runs, &(&1["trigger"]["summary"] =~ title))
    context
  end

  step "the phone is no longer registered for push", context do
    :ok = drain()
    assert Push.registrations() == %{}
    context
  end

  # --- helpers ----------------------------------------------------------------------------

  defp install(context) do
    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)
    context |> Fixtures.ensure() |> Fixtures.rescan()
  end

  defp enable(context) do
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(@id)
    context
  end

  defp register(context) do
    Mc.ensure(PushPhone.service())
    input = PushPhone.registration(context.phone)
    {{:ok, %{}}, context} = World.call(context, "hal-c2.registerPush", input, "phone")
    :ok = drain()
    context
  end

  # The core hands its alert event out, then the plugin's deliveries land.
  defp drain do
    :ok = Push.drain()
    if Code.ensure_loaded?(HalC2Plugins.WebPush), do: apply(HalC2Plugins.WebPush, :drain, [])
    :ok
  end

  # The flow's runs once one of them ended and none is going, waited for on its
  # stream — a run the alert started is a receipt there, not a timing guess.
  defp await_flow(_context, id) do
    World.await_stream(Flows.stream_id(id), fn state ->
      runs = StreamState.list(state, "flowRun")
      runs != [] and Enum.all?(runs, &(&1["status"] in ~w(completed failed cancelled))) and runs
    end)
  end
end
