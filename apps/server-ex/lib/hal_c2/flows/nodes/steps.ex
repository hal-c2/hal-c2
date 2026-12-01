defmodule HalC2.Flows.Nodes.Template do
  @moduledoc """
  Text from a template: `{{name}}` takes the variable of that name, `{{a.b}}` a field
  of one. A name it does not know stays as written.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "text.template",
      "label" => "Template",
      "description" => "Writes text, filling in {{names}} from its variables.",
      "category" => "transform",
      "role" => "step",
      "inputs" => [input("variables", "Variables", "any", true)],
      "outputs" => [output("text", "Text", "text")],
      "config" => [setting("template", "Template", "longText")]
    })
  end

  @impl true
  def run(inputs, config, _ctx),
    do: {:ok, %{"text" => render(config["template"] || "", inputs["variables"])}}

  @doc "Fills `template` from `variables`."
  def render(template, variables) when is_binary(template) do
    vars =
      case variables do
        nil -> %{}
        %{} = map -> map
        other -> %{"value" => other}
      end

    Regex.replace(~r/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/, template, fn whole, name ->
      case lookup(vars, String.split(name, ".")) do
        {:ok, value} -> to_text(value)
        :error -> whole
      end
    end)
  end

  defp lookup(value, []), do: {:ok, value}

  defp lookup(%{} = map, [key | rest]) do
    case Map.fetch(map, key) do
      {:ok, value} -> lookup(value, rest)
      :error -> :error
    end
  end

  defp lookup(_value, _path), do: :error
end

defmodule HalC2.Flows.Nodes.AgentRun do
  @moduledoc """
  Starts a thread in a project with the prompt as its first message, waits up to an
  hour for that turn to end, and gives the agent's last words and the thread. A run
  that gives up on the turn, at the hour or cancelled, stops it (`stop_turn/1`).
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.StreamState

  @cap :timer.hours(1)
  @recheck :timer.seconds(5)
  @ended ~w(completed failed cancelled interrupted)

  @impl true
  def spec do
    spec(%{
      "type" => "agent.run",
      "label" => "Agent",
      "description" => "Starts a thread with the prompt and passes on the agent's answer.",
      "category" => "ai",
      "role" => "step",
      "inputs" => [input("prompt", "Prompt", "text")],
      "outputs" => [output("text", "Answer", "text"), output("thread", "Thread", "thread")],
      "config" => [setting("projectId", "Project", "text")]
    })
  end

  @impl true
  def run(inputs, config, ctx) do
    case text(config, "projectId") do
      nil -> {:error, "Choose the project the agent works in."}
      project_id -> start(project_id, to_text(inputs["prompt"]), ctx)
    end
  end

  defp start(project_id, prompt, ctx) do
    thread_id = HalC2.Environment.uuid4()
    message_id = HalC2.Environment.uuid4()

    # The wait runs in its own process, so the thread's stream messages never reach
    # the run's mailbox, and the watch ends with it.
    task =
      Task.async(fn ->
        HalC2.Streams.watch(thread_id, self())

        launched =
          HalC2.Orchestration.launch_thread(%{
            "threadId" => thread_id,
            "projectId" => project_id,
            "title" => String.slice(prompt, 0, 60),
            "commandId" => "flow:#{ctx.run_id}:#{ctx.node_id}",
            "createdBy" => "user",
            "initialMessage" => %{
              "messageId" => message_id,
              "text" => prompt,
              "attachments" => []
            }
          })

        case launched do
          {:ok, _} ->
            ctx.thread.(thread_id)
            ctx.waiting.()
            await(thread_id, message_id)

          {:error, message} when is_binary(message) ->
            {:error, message}

          other ->
            {:error, "The thread did not start: #{inspect(other)}"}
        end
      end)

    case Task.yield(task, @cap) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, text}} ->
        {:ok, %{"text" => text, "thread" => %{"threadId" => thread_id}}}

      {:ok, {:error, message}} ->
        {:error, message}

      nil ->
        stop_turn(thread_id)
        {:error, "The agent did not finish within an hour."}
    end
  end

  @doc "Stops the turn going on `thread_id`, if any, for a run that gave up on it."
  def stop_turn(thread_id) do
    if Enum.any?(
         StreamState.list(HalC2.Streams.state(thread_id), "run"),
         &(&1["status"] not in @ended)
       ) do
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => thread_id,
        "holdQueue" => false
      })
    end

    :ok
  end

  # Waits for the turn `message_id` started to end, as the thread's stream says. Each
  # wait is bounded, so the loop looks again at least every few seconds, and the wait
  # as a whole ends from outside: `start/3` gives up at `@cap`, and cancelling the run
  # kills the run's process and this one, linked to it.
  defp await(thread_id, message_id) do
    state = HalC2.Streams.state(thread_id)

    case Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == message_id)) do
      %{"status" => "completed"} = run ->
        {:ok, answer(state, run["id"])}

      %{"status" => status} when status in @ended ->
        {:error, "The agent's turn ended #{status}."}

      _ ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> await(thread_id, message_id)
        after
          @recheck -> await(thread_id, message_id)
        end
    end
  end

  defp answer(state, run_id) do
    state
    |> StreamState.list("message")
    |> Enum.filter(&(&1["runId"] == run_id and &1["role"] == "assistant"))
    |> Enum.sort_by(&{&1["createdAt"], &1["id"]})
    |> List.last()
    |> case do
      nil -> ""
      message -> message["text"] || ""
    end
  end
end

defmodule HalC2.Flows.Nodes.ImageGenerate do
  @moduledoc "Makes an image from a prompt into a Space (`HalC2.Space.generate_image/3`)."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "image.generate",
      "label" => "Make an image",
      "description" => "Makes an image from the prompt and keeps it in a Space.",
      "category" => "ai",
      "role" => "step",
      "inputs" => [input("prompt", "Prompt", "text")],
      "outputs" => [output("image", "Image", "image")],
      "config" => [setting("spaceId", "Space", "text")]
    })
  end

  @impl true
  def run(inputs, config, ctx) do
    with space_id when is_binary(space_id) <- text(config, "spaceId"),
         _ = ctx.waiting.(),
         {:ok, image} <- HalC2.Space.generate_image(space_id, to_text(inputs["prompt"])) do
      image = if is_map(image["image"]), do: image["image"], else: image
      {:ok, %{"image" => Map.put(image, "spaceId", space_id)}}
    else
      nil -> {:error, "Choose the Space the image goes in."}
      {:error, _code, message} -> {:error, message}
      {:error, message} -> {:error, to_text(message)}
    end
  end
end

defmodule HalC2.Flows.Nodes.StateRead do
  @moduledoc "Reads a value the flow kept (`HalC2.Flows.Nodes.StateWrite`)."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "state.read",
      "label" => "Read state",
      "description" => "Reads a value the flow kept from an earlier run.",
      "category" => "read",
      "role" => "step",
      "outputs" => [output("value", "Value", "any")],
      "config" => [setting("key", "Key", "text"), setting("default", "When unset", "text")]
    })
  end

  @impl true
  def run(_inputs, config, ctx) do
    case text(config, "key") do
      nil ->
        {:error, "Name the key to read."}

      key ->
        {:ok, %{"value" => Map.get(HalC2.Flows.State.read(ctx.flow_id), key, config["default"])}}
    end
  end
end

defmodule HalC2.Flows.Nodes.StateWrite do
  @moduledoc "Keeps a value for the flow's later runs, in the flow's own file."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "state.write",
      "label" => "Write state",
      "description" => "Keeps a value for the flow's later runs.",
      "category" => "effect",
      "role" => "sink",
      "inputs" => [input("value", "Value", "any")],
      "config" => [setting("key", "Key", "text", %{"default" => "last"})]
    })
  end

  @impl true
  def run(inputs, config, ctx) do
    HalC2.Flows.State.write(ctx.flow_id, text(config, "key", "last"), inputs["value"])
    {:ok, %{}}
  end
end

defmodule HalC2.Flows.Nodes.Setting do
  @moduledoc """
  Reads one setting of the plugin that ships the flow, as the plugin uses it when the
  node runs (`HalC2.Plugins.setting/2`): a saved change counts from the next run, and
  the value never lands in the node's config. In a flow no plugin owns it fails.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "setting",
      "label" => "Setting",
      "description" => "Reads one of the settings of the plugin that ships the flow.",
      "category" => "read",
      "role" => "step",
      "outputs" => [output("value", "Value", "any")],
      "config" => [setting("key", "Key", "text")]
    })
  end

  @impl true
  def run(_inputs, config, ctx) do
    owner = ctx[:owner] || (HalC2.Flows.get(ctx.flow_id) || %{})["owner"]

    case {owner, text(config, "key")} do
      {_, nil} ->
        {:error, "Name the setting to read."}

      {%{"type" => "plugin", "pluginId" => plugin}, key} ->
        with {:ok, value} <- HalC2.Plugins.setting(plugin, key), do: {:ok, %{"value" => value}}

      _ ->
        {:error,
         "A setting node reads its plugin's settings, so it only runs in a plugin's flow."}
    end
  end
end
