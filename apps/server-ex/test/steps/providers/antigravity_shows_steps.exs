defmodule HalC2.Steps.Providers.AntigravityShows do
  @moduledoc """
  Steps for `features/providers/antigravity.feature` on what Antigravity is sent of a
  message's files, what the thread shows of its edits and subagents, and which models the
  picker offers, on the
  environment and the helpers of `HalC2.Steps.Providers.Antigravity`: Google's runtime is
  the scripted fake (`HalC2.Test.FakeAcp` with `googleAuth`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Steps.Providers.Antigravity, as: Steps
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @instance "antigravity"

  # --- attachments ----------------------------------------------------------------------

  # Each file's own form is a block of the prompt; the message says where every one is saved.
  step "the attachment is sent by its saved path", context do
    FakeAcp.await_run(context, "completed")
    [%{"prompt" => [%{"type" => "text", "text" => text} | blocks]}] = Steps.prompts(context)

    for attachment <- context.attachments,
        do: assert(text =~ "is saved at: #{HalC2.Attachments.path(attachment)}]")

    # Three audio clips of 15 MiB fit in the 50 MiB a message may carry, a fourth does not.
    fits = if length(context.attachments) == 4, do: ~w(audio audio audio), else: []
    assert Enum.map(blocks, & &1["type"]) == fits
    context
  end

  # The first release that takes a video, on a model of Gemini's.
  @gemini [
    %{
      "id" => "model",
      "name" => "Model",
      "type" => "select",
      "category" => "model",
      "currentValue" => "gemini-3.8-flash",
      "options" => [%{"value" => "gemini-3.8-flash", "name" => "Gemini 3.8 Flash"}]
    }
  ]

  step "the user sends a message to Antigravity with an MP4 video attached", context do
    FakeAcp.configure(
      context,
      &Map.merge(&1, %{"version" => "1.4.5", "configOptions" => @gemini})
    )

    model = %{"instanceId" => @instance, "model" => "gemini-3.8-flash"}

    context =
      context
      |> Steps.signed_in()
      |> FakeAcp.thread("Work", "full-access", %{"modelSelection" => model})

    attachment = %{
      "type" => "file",
      "id" => "att-video",
      "name" => "demo.mp4",
      "mimeType" => "video/mp4"
    }

    path = Path.join(HalC2.Attachments.dir(), "att-video.mp4")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "MP4DATA")

    context
    |> FakeAcp.send_message("What happens here?", nil, %{"attachments" => [attachment]})
    |> Map.put(:video, path)
  end

  # ACP has no block for a video: Antigravity sends the model the one a link names.
  step "Antigravity receives the video itself, not its file path", context do
    FakeAcp.await_run(context, "completed")
    [%{"prompt" => [%{"type" => "text"} | blocks]}] = Steps.prompts(context)

    assert blocks == [
             %{
               "type" => "resource_link",
               "uri" => "file://" <> context.video,
               "name" => "demo.mp4",
               "mimeType" => "video/mp4",
               "size" => 7
             }
           ]

    context
  end

  # --- files that are not text ------------------------------------------------------------

  step ~r/^the project has an image "(?<name>[^"]+)"$/, %{args: [name]} = context do
    png = <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 13, "IHDR">>
    File.write!(Path.join(World.project(context).root, name), png)
    Map.put(context, :asked, name)
  end

  step ~r/^the project has a file "(?<name>[^"]+)" that holds NUL bytes$/,
       %{args: [name]} = context do
    File.write!(Path.join(World.project(context).root, name), "rows" <> <<0, 0>> <> "rows")
    Map.put(context, :asked, name)
  end

  step "Antigravity asks for that file as text", context do
    ask = %{"method" => "fs/read_text_file", "params" => %{"path" => context.asked}}

    context
    |> Steps.script_turn(%{"match" => "read it", "steps" => [%{"request" => ask}]})
    |> Steps.run_turn("read it")
  end

  step ~r/^Antigravity is told "(?<error>File '.+)"$/, %{args: [error]} = context do
    FakeAcp.await_run(context, "completed")
    assert [%{"error" => %{"message" => ^error}}] = FakeAcp.answers(context)
    context
  end

  # --- subagents --------------------------------------------------------------------------

  step ~r/^Antigravity (?<version>[\d.]+) starts subagents with its "(?<tool>[^"]+)" tool$/,
       %{args: [version, tool]} = context do
    FakeAcp.configure(context, &Map.put(&1, "version", version))
    task = %{"type" => "content", "content" => %{"type" => "text", "text" => "Check the tests"}}

    call = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "subagents-1",
      "title" => "Running #{tool}",
      "kind" => "other",
      "status" => "in_progress",
      "content" => [task]
    }

    ended = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "subagents-1",
      "status" => "completed"
    }

    context =
      context
      |> Steps.script_turn(%{
        "match" => "split the work",
        "steps" => [%{"update" => call}, %{"update" => ended}, %{"text" => "Done."}]
      })
      |> Steps.run_turn("split the work")

    Map.put(context, :run_state, FakeAcp.await_run(context, "completed"))
  end

  # --- its own edits ------------------------------------------------------------------------

  @cart "export const rate = 0.2;\nexport const fee = 1;\nexport const cap = 9;\n"
  @edited String.replace(@cart, "fee = 1", "fee = 2")

  # Outside Antigravity's own feature, which installs it first, the thread starts with the
  # user's message.
  step "an Antigravity thread in supervised", context do
    if context[:provider],
      do: supervised_thread(context),
      else: HalC2.Steps.Providers.PermissionModes.antigravity_thread(context, "supervised")
  end

  defp supervised_thread(context) do
    path = Path.join(World.project(context).root, "src/cart.ts")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @cart)

    context
    |> Steps.signed_in()
    |> FakeAcp.thread("Work", "approval-required")
    |> Map.put(:cart, path)
  end

  step "Antigravity is started for the thread", context do
    context = FakeAcp.send_message(context, "hello")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "it is told HAL-C2 reads workspace files for it, but not that HAL-C2 writes them",
       context do
    [%{"params" => %{"clientCapabilities" => told}}] = FakeAcp.received(context, "initialize")
    assert told["fs"] == %{"readTextFile" => true, "writeTextFile" => false}
    context
  end

  # The edit names the text it replaces, not where that is; the turn stays at its approval.
  step ~r/^Antigravity changes one line of "(?<file>[^"]+)"$/, %{args: [file]} = context do
    edit = %{
      "toolCallId" => "edit-1",
      "title" => "Edit #{file}",
      "kind" => "edit",
      "status" => "pending",
      "locations" => [%{"path" => context.cart}],
      "content" => [
        %{
          "type" => "diff",
          "path" => context.cart,
          "oldText" => "export const fee = 1;",
          "newText" => "export const fee = 2;"
        }
      ]
    }

    ended = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "edit-1",
      "status" => "completed"
    }

    context
    |> Steps.script_turn(%{
      "match" => "raise the fee",
      "steps" => [%{"permission" => edit}, %{"waitFile" => "edited"}, %{"update" => ended}]
    })
    |> FakeAcp.send_message("raise the fee")
  end

  @diff """
  diff --git a/src/cart.ts b/src/cart.ts
  --- a/src/cart.ts
  +++ b/src/cart.ts
  @@ -1,3 +1,3 @@
   export const rate = 0.2;
  -export const fee = 1;
  +export const fee = 2;
   export const cap = 9;
  """

  step "the change is shown as a one-line diff", context do
    request = FakeAcp.await_request(context)
    state = World.stream(context, "Work")
    assert %{"diffStr" => @diff, "additions" => 1, "deletions" => 1} = change(state)
    assert File.read!(context.cart) == @cart
    Map.merge(context, %{asked: request, asking: state})
  end

  # The change keeps its diff once the file holds the edit, where its old text is gone.
  step "the approval carries that diff", context do
    items = Steps.turn_items(context.asking)
    assert [%{"diff" => @diff}] = Enum.filter(items, &(&1["type"] == "approval_request"))

    FakeAcp.respond(context, context.asked["id"], %{"decision" => "accept"})
    File.write!(context.cart, @edited)
    Steps.release_file(context, "edited")
    FakeAcp.await_runs(context, 2)

    assert %{"diffStr" => @diff, "status" => "completed"} = change(World.stream(context, "Work"))
    context
  end

  defp change(state) do
    assert [change] = Enum.filter(Steps.turn_items(state), &(&1["type"] == "file_change"))
    change
  end

  # --- the models -----------------------------------------------------------------------------

  step ~r/^the Google account can use "(?<one>[^"]+)", "(?<two>[^"]+)" and "(?<three>[^"]+)"$/,
       %{args: names} = context do
    context
    |> Steps.signed_in()
    |> lists(for name <- names, do: {name |> String.downcase() |> String.replace(" ", "-"), name})
  end

  step "the Antigravity models are refreshed", context do
    refresh(context)
  end

  step "all three are offered in the model picker", context do
    assert length(context.listed) == 3
    {_providers, context} = await_offered(context, context.listed)
    context
  end

  step ~r/^Antigravity lists "(?<one>[^"]+)" and "(?<two>[^"]+)" both as "(?<name>[^"]+)"$/,
       %{args: [one, two, name]} = context do
    context
    |> Steps.signed_in()
    |> lists([{one, name}, {two, name}])
    |> refresh()
    |> Map.put(:picker_instance, @instance)
  end

  step ~r/^the second reads "(?<shown>[^"]+)"$/, %{args: [shown]} = context do
    [first, {second, _name}] = context.listed
    {_providers, context} = await_offered(context, [first, {second, shown}])
    context
  end

  # What the runtime lists the next time a session opens, as `{id, name}`.
  defp lists(context, models) do
    options = for {id, name} <- models, do: %{"value" => id, "name" => name}
    current = hd(options)["value"]
    [option] = @gemini
    option = %{option | "options" => options, "currentValue" => current}

    context
    |> FakeAcp.configure(&Map.put(&1, "configOptions", [option]))
    |> Map.put(:listed, models)
  end

  defp refresh(context) do
    params = %{"instanceId" => @instance, "refreshModels" => true}
    {_reply, context} = World.call!(context, "server.refreshProviders", params)
    context
  end

  defp await_offered(context, models) do
    FakeAcp.await_providers(context, fn providers ->
      entry = FakeAcp.find(providers, @instance)
      models == for(model <- entry["models"] || [], do: {model["slug"], model["name"]})
    end)
  end
end
