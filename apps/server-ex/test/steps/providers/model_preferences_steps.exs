defmodule HalC2.Steps.Providers.ModelPreferences do
  @moduledoc """
  Steps for the environment's model preferences in `features/providers/models.feature`:
  favourite, hidden and ordered models kept in the MC's settings
  (`HalC2.Settings.ModelPreferences`), changed one model at a time with
  `hal-c2.updateModelPreferences` and pushed to every client subscribed to the config.
  Models are Claude's on the test fakes, named as the picker shows them ("Opus").
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @claude "claudeAgent"

  # --- clients ------------------------------------------------------------------------------

  step "the desktop and the phone are connected to the same environment", context do
    context = World.fake_providers(context)

    Enum.reduce(~w(desktop phone), context, fn name, context ->
      id = System.unique_integer([:positive])
      client = Mc.sub(World.client(context, name), id, %{"type" => "config", "mc" => mc()})
      {_frame, client} = Mc.await_config(client, id)

      context
      |> World.put_client(name, client)
      |> put_in([Access.key(:config_subs, %{}), name], id)
    end)
  end

  step "the user favourites {string} and hides {string} on the desktop",
       %{args: [favourite, hidden]} = context do
    change(context, "desktop", [
      favourite(context, favourite, true),
      hidden(context, hidden, true)
    ])
  end

  step "the phone's model picker lists {string} as a favourite and leaves {string} out, without reloading",
       %{args: [favourite, hidden]} = context do
    favourite = slug(context, favourite)
    hidden = slug(context, hidden)

    pushed(context, "phone", fn settings ->
      %{"provider" => @claude, "model" => favourite} in (settings["favorites"] || []) and
        hidden in hidden(settings)
    end)
  end

  step "the user shows {string} again on the phone", %{args: [name]} = context do
    change(context, "phone", [hidden(context, name, false)])
  end

  step "the desktop offers {string} again", %{args: [name]} = context do
    model = slug(context, name)
    pushed(context, "desktop", &(model not in hidden(&1)))
  end

  # --- moving a device's lists in -----------------------------------------------------------

  step "a client kept favourite and hidden models on its device before the environment kept them",
       context do
    context = World.fake_providers(context)
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    assert settings["favorites"] == nil and settings["providerModelPreferences"] == nil

    Map.put(context, :device, %{
      "favorites" => [%{"provider" => @claude, "model" => slug(context, "Opus")}],
      "providerModelPreferences" => %{
        @claude => %{"hiddenModels" => [slug(context, "Haiku")], "modelOrder" => []}
      }
    })
  end

  step "it connects to an environment that keeps none yet", context do
    change(context, "default", [Map.put(context.device, "type", "migrate")])
  end

  step "the environment takes the device's favourites and hidden models", context do
    settings = settings(context)
    assert settings["favorites"] == context.device["favorites"]
    assert hidden(settings) == [slug(context, "Haiku")]
    context
  end

  # Cleared on the environment, then another device that still has its lists connects.
  step "a list the user cleared stays cleared", context do
    context =
      change(context, "default", [
        favourite(context, "Opus", false),
        hidden(context, "Haiku", false)
      ])

    context = change(context, "another", [Map.put(context.device, "type", "migrate")])
    settings = settings(context)
    assert settings["favorites"] == []
    assert hidden(settings) == []
    context
  end

  # --- two clients at once --------------------------------------------------------------------

  # Both requests are on the wire before either reply is read.
  step "the desktop favourites {string} while the phone hides {string} at the same time",
       %{args: [favourite, hidden]} = context do
    context = World.fake_providers(context)

    sent =
      for {name, change} <- [
            {"desktop", favourite(context, favourite, true)},
            {"phone", hidden(context, hidden, true)}
          ] do
        id = System.unique_integer([:positive])

        client =
          Mc.rpc(
            World.client(context, name),
            context.mc.environment,
            id,
            "hal-c2.updateModelPreferences",
            %{"changes" => [change]}
          )

        {name, id, client}
      end

    Enum.reduce(sent, context, fn {name, id, client}, context ->
      {frame, client} =
        Mc.await(client, &(&1["id"] == id and &1["t"] in ~w(rpc.result rpc.error)))

      assert frame["t"] == "rpc.result", "#{name}'s change failed: #{inspect(frame)}"
      World.put_client(context, name, client)
    end)
  end

  step "the environment keeps {string} as a favourite and {string} hidden",
       %{args: [favourite, hidden]} = context do
    settings = settings(context)

    assert settings["favorites"] == [
             %{"provider" => @claude, "model" => slug(context, favourite)}
           ]

    assert hidden(settings) == [slug(context, hidden)]
    context
  end

  # --- what agents delegate to ----------------------------------------------------------------

  step "the user hid {string} and added the custom model {string}",
       %{args: [name, custom]} = context do
    context = World.fake_providers(context)
    World.merge_settings(%{"providers" => %{@claude => %{"customModels" => [custom]}}})

    context
    |> change("default", [hidden(context, name, true)])
    |> World.create_thread("parent")
    |> Map.merge(%{hidden_model: slug(context, name), custom_model: custom})
  end

  step "an agent asks the MC for its orchestrator capabilities", context do
    assert {:ok, %{"providers" => [claude]}} =
             World.mcp_tool(context, "parent", "orchestrator_capabilities", %{
               "providerInstanceId" => @claude
             })

    context
    |> Map.put(:listed, Enum.map(claude["models"], & &1["id"]))
    |> Map.put(
      :marked,
      for(%{"favorite" => mark, "id" => id} <- claude["models"], do: {id, mark})
    )
  end

  step "the user favourited {string} and {string} and then hid {string}",
       %{args: [first, second, hidden]} = context do
    context = World.fake_providers(context)

    context
    |> change("default", [favourite(context, first, true), favourite(context, second, true)])
    |> change("default", [hidden(context, hidden, true)])
    |> World.create_thread("parent")
  end

  step "{string} is marked as a favourite and no other model is", %{args: [name]} = context do
    assert context.marked == [{slug(context, name), true}]
    context
  end

  step "{string} is not offered to agents", %{args: [name]} = context do
    refute slug(context, name) in context.listed
    context
  end

  step "{string} is not listed and {string} is", %{args: [_hidden, _custom]} = context do
    refute context.hidden_model in context.listed
    assert context.custom_model in context.listed
    context
  end

  step "the user added the custom model {string} and hid it", %{args: [custom]} = context do
    context = World.fake_providers(context)
    World.merge_settings(%{"providers" => %{@claude => %{"customModels" => [custom]}}})

    context
    |> change("default", [hidden(context, custom, true)])
    |> World.create_thread("parent")
    |> Map.merge(%{hidden_model: custom})
  end

  step "an agent running on {string} while the user hides {string}",
       %{args: [name, _hidden]} = context do
    context = World.fake_providers(context)

    context
    |> change("default", [hidden(context, name, true)])
    |> World.create_thread("parent", nil, %{
      "modelSelection" => %{"instanceId" => @claude, "model" => slug(context, name)}
    })
    |> Map.put(:hidden_model, slug(context, name))
  end

  step "that agent asks the MC for its orchestrator capabilities", context do
    assert {:ok, %{"providers" => [claude]}} =
             World.mcp_tool(context, "parent", "orchestrator_capabilities", %{
               "providerInstanceId" => @claude
             })

    Map.put(context, :listed, Enum.map(claude["models"], & &1["id"]))
  end

  step "{string} is still offered to agents", context do
    assert context.hidden_model in context.listed
    context
  end

  # --- helpers --------------------------------------------------------------------------------

  defp mc, do: Atom.to_string(node())

  # The change a picker sends for one Claude model, named as the picker shows it; a
  # custom model is named by its slug.
  defp favourite(context, name, on),
    do: %{
      "type" => "favorite",
      "provider" => @claude,
      "model" => slug(context, name),
      "favorite" => on
    }

  defp hidden(context, name, on),
    do: %{
      "type" => "hidden",
      "provider" => @claude,
      "model" => slug(context, name),
      "hidden" => on
    }

  defp hidden(settings),
    do: get_in(settings, ["providerModelPreferences", @claude, "hiddenModels"]) || []

  defp change(context, client, changes) do
    {_reply, context} =
      World.call!(context, "hal-c2.updateModelPreferences", %{"changes" => changes}, client)

    context
  end

  defp settings(context) do
    {%{"settings" => settings}, _} = World.call!(context, "hal-c2.readSettings")
    settings
  end

  # The `config.settings` push on `client`'s config subscription matching `fun`.
  defp pushed(context, client, fun) do
    id = context.config_subs[client]

    {_frame, socket} =
      Mc.await(
        World.client(context, client),
        &(&1["t"] == "config.settings" and &1["id"] == id and fun.(&1["settings"])),
        10_000
      )

    World.put_client(context, client, socket)
  end

  defp slug(context, name) do
    case World.provider(context, @claude) do
      %{"models" => models} ->
        (Enum.find(models, &(&1["name"] =~ name)) || flunk("Claude has no #{name}"))["slug"]

      nil ->
        flunk("Claude is not listed")
    end
  end
end
