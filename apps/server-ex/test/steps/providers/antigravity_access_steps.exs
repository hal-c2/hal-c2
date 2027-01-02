defmodule HalC2.Steps.Providers.AntigravityAccess do
  @moduledoc """
  Steps for `features/providers/antigravity.feature` on how an instance that uses an API key
  names its access while it is not connected, on the environment and the helpers of
  `HalC2.Steps.Providers.Antigravity`. What the provider's entry and its sign-in service say
  is what the clients draw: a method of type `credentials` is connected, not signed in with.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Acp.Antigravity
  alias HalC2.Steps.Providers.Antigravity, as: Steps
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @instance "antigravity"
  @methods %{"Gemini API key" => "gemini-api-key", "Agent Platform" => "agent-platform"}

  step ~r/^the Antigravity instance uses (?<method>Gemini API key|Agent Platform) and has not connected yet$/,
       %{args: [method]} = context do
    context = use_key(context, method)
    assert Antigravity.account(@instance) == nil
    context
  end

  # --- the runtime ------------------------------------------------------------------------

  # No client follows the install yet, so none was told a word of it.
  step "the MC has not yet reported whether the Antigravity runtime is installed", context do
    File.rm_rf!(Antigravity.managed_dir())
    HalC2.Acp.forget(@instance)
    refute Map.has_key?(context, :install_sub)
    context
  end

  step "the user opens Antigravity's provider settings", context do
    {providers, context} = FakeAcp.open_config(context)
    Map.put(context, :entry, FakeAcp.find(providers, @instance))
  end

  # The words are the client's. They rest on the entry saying that the MC installs this
  # runtime, and on no install state having come.
  step ~r/^the runtime reads "Checking the Antigravity runtime"$/, context do
    assert %{"setup" => %{"canInstall" => true}} = context.entry
    refute Map.has_key?(context, :install_first)
    context
  end

  step "the user can install the runtime", context do
    context = Steps.downloading(context)
    send(context.fetch_worker, :go)
    {states, context} = Steps.collect_install(context, &(&1["phase"] in ~w(succeeded failed)))
    assert %{"phase" => "succeeded", "installedVersion" => version} = List.last(states)
    assert {:ok, %{source: "managed", version: ^version}} = Antigravity.resolve(nil)
    context
  end

  # --- access by an API key ---------------------------------------------------------------

  step "the Antigravity instance uses a Gemini API key", context do
    use_key(context, "Gemini API key")
  end

  defp use_key(context, method) do
    FakeAcp.settings(
      &put_in(&1, ["providers", @instance], %{
        "enabled" => true,
        "authMethod" => Map.fetch!(@methods, method),
        "apiKey" => "made-up-key"
      })
    )

    HalC2.Acp.load([@instance])
    Map.put(context, :access, method)
  end

  step "the user opens its setup", context do
    entry = FakeAcp.entry(@instance)
    assert entry["auth"]["status"] == "unknown"
    # Connecting needs no browser: the key alone lets the account in.
    context = context |> Steps.start_flow() |> Steps.await_auth(~w(succeeded failed waiting))
    Map.merge(context, %{entry: entry, connected: context.auth})
  end

  step ~r/^it describes access by (?<method>Gemini API key|Agent Platform) and offers "Connect"$/,
       %{args: [method]} = context do
    assert context.entry["message"] ==
             "Antigravity is installed. Connect with #{method} to load models."

    assert %{"type" => type, "label" => ^method} = context.entry["auth"]
    assert type == @methods[method]
    assert context.entry["setup"]["canAuthenticate"]

    assert %{"phase" => "succeeded", "message" => "Connected to Antigravity."} =
             context.connected

    assert [%{"name" => ^method, "type" => "credentials"}] = context.connected["methods"]
    context
  end

  step "it does not mention Google account access or offer \"Sign in\"", context do
    # The settings form names every method; what is said of this instance names its own.
    said = [context.entry["message"], context.entry["auth"], context.connected]
    refute inspect(said) =~ ~r/Google|sign[ -]in/i
    context
  end

  step "its authentication is cleared", context do
    context = context |> Steps.start_flow() |> Steps.await_auth(~w(succeeded failed))
    assert FakeAcp.entry(@instance)["auth"]["status"] == "authenticated"

    {reply, context} =
      World.call!(context, "provider.auth.logout", %{"instanceId" => @instance})

    Map.merge(context, %{entry: FakeAcp.entry(@instance), signed_out: reply})
  end

  step "it still describes access by Gemini API key and offers \"Connect\"", context do
    assert %{"phase" => "idle", "message" => "Signed out of Antigravity."} = context.signed_out
    assert [%{"type" => "credentials"}] = context.signed_out["methods"]

    assert %{
             "message" => "Connect with Gemini API key to use Antigravity and load models.",
             "auth" => %{
               "status" => "unauthenticated",
               "type" => "gemini-api-key",
               "label" => "Gemini API key"
             }
           } = context.entry

    context
  end
end
