defmodule HalC2.Steps.Composer.Attachments do
  @moduledoc "Steps for `features/composer/attachments.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # A drawing that would run a script twice over, by its `<script>` and its `onload`,
  # if it were ever opened as a document of the MC's origin.
  # What the agent reads for a message of images and no words (upstream #16480).
  @attachments_only "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]"

  @scripted_svg ~s{<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8" onload="alert(1)">} <>
                  ~s{<script>alert(2)</script><circle cx="4" cy="4" r="4"/></svg>}

  step "a client asks to upload a {word} of {int} MB", %{args: [kind, mb]} = context do
    {reply, context} =
      World.call(context, "attachments.createUploadUrl", %{
        "type" => kind,
        "name" => if(kind == "image", do: "shot.png", else: "notes.pdf"),
        "mimeType" => if(kind == "image", do: "image/png", else: "application/pdf"),
        "sizeBytes" => mb * 1024 * 1024
      })

    Map.put(context, :reply, reply)
  end

  step "the MC refuses with {string}", %{args: [message]} = context do
    assert {:error, error, _} = context.reply
    assert error == message
    context
  end

  step "a client uploaded {string} but never sent a message with it",
       %{args: [name]} = context do
    body = "%PDF-1.4 notes"

    {%{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "file",
        "name" => name,
        "mimeType" => "application/pdf",
        "sizeBytes" => byte_size(body)
      })

    :ok = HalC2.Attachments.store(token, body)
    path = HalC2.Attachments.path(%{"id" => id})
    assert File.exists?(path)
    Map.put(context, :upload_path, path)
  end

  # The upload is backdated past a day; the MC sweeps unclaimed uploads when a
  # client next asks for an upload, at most every 15 minutes.
  step "more than 24 hours pass", context do
    File.touch!(context.upload_path, System.os_time(:second) - 25 * 60 * 60)
    :persistent_term.erase({HalC2.Attachments, :swept})

    {_, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "image",
        "name" => "later.png",
        "mimeType" => "image/png",
        "sizeBytes" => 10
      })

    context
  end

  step "the MC discards the unclaimed upload", context do
    refute File.exists?(context.upload_path)
    context
  end

  step ~r/^the draft holds (?<chars>[\d,]+) characters of text and four attached files$/,
       %{args: [chars]} = context do
    chars = chars |> String.replace(",", "") |> String.to_integer()

    {attachments, context} =
      Enum.map_reduce(1..4, context, fn n, context ->
        name = "file-#{n}.txt"
        bytes = "attachment #{n}\n"

        {%{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}, context} =
          World.call!(context, "attachments.createUploadUrl", %{
            "type" => "file",
            "name" => name,
            "mimeType" => "text/plain",
            "sizeBytes" => byte_size(bytes)
          })

        :ok = HalC2.Attachments.store(token, bytes)

        {%{
           "type" => "file",
           "id" => id,
           "name" => name,
           "mimeType" => "text/plain",
           "sizeBytes" => byte_size(bytes)
         }, context}
      end)

    text = "0123456789" |> String.duplicate(div(chars, 10) + 1) |> String.slice(0, chars)
    Map.merge(context, %{draft_text: text, draft_attachments: attachments})
  end

  step "the user sends it", context do
    context = World.providers(context)
    before = length(World.provider_inputs(context))
    thread = World.current(context)

    {{:ok, _}, context} =
      World.dispatch(
        context,
        World.message_command(context, thread, context.draft_text, %{
          "attachments" => context.draft_attachments
        })
      )

    World.await_state(context, thread, fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] not in ["starting", "queued"])
      )
    end)

    inputs = World.provider_inputs(context)
    assert length(inputs) == before + 1

    received =
      inputs |> List.last() |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join(& &1["text"])

    Map.put(context, :received, received)
  end

  step "the provider receives the saved path of each of the four files", context do
    for n <- 1..4 do
      assert [_, path] =
               Regex.run(
                 ~r/\[Attached file "file-#{n}\.txt" is saved at: ([^\]]+)\]/,
                 context.received
               ),
             "no saved path for file-#{n}.txt in the provider's text"

      assert File.exists?(path)
    end

    context
  end

  # Attached in the draft (uploaded, not yet sent) and saved in the project, where the
  # file viewer opens it.
  step "{string} holds a script", %{args: [name]} = context do
    bytes = @scripted_svg

    {%{"attachmentId" => id, "relativeUrl" => url}, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "image",
        "name" => name,
        "mimeType" => "image/svg+xml",
        "sizeBytes" => byte_size(bytes)
      })

    assert {204, _, _} = Mc.request(context.mc, :post, url, body: bytes)
    File.write!(Path.join(World.project(context).root, name), bytes)

    attachment = %{
      "type" => "image",
      "id" => id,
      "name" => name,
      "mimeType" => "image/svg+xml",
      "sizeBytes" => byte_size(bytes)
    }

    Map.put(context, :svg, %{name: name, bytes: bytes, attachment: attachment})
  end

  # Each address a client draws the picture from, fetched over HTTP as a browser
  # would if the user ever opened it: the draft's upload, the sent message's
  # attachment (inline in the timeline, and as the attachment viewer and the TUI ask
  # for it), and the project file in the file viewer.
  step "the user sees its picture in the draft, the message or the file viewer", context do
    %{name: name, attachment: attachment} = context.svg
    title = World.current(context)
    thread_id = World.thread_id(context, title)

    {draft, context} = fetch_asset(context, attachment_resource(attachment["id"], "inline"))

    context = World.providers(context)
    command = World.message_command(context, title, "look", %{"attachments" => [attachment]})
    {{:ok, _}, context} = World.dispatch(context, command)

    [claimed] =
      context
      |> World.stream(title)
      |> HalC2.StreamState.list("message")
      |> Enum.find(&(&1["id"] == command["messageId"]))
      |> Map.fetch!("attachments")

    {timeline, context} = fetch_asset(context, attachment_resource(claimed["id"], "inline"))

    {viewer, context} =
      fetch_asset(context, %{
        "_tag" => "attachment",
        "attachmentId" => claimed["id"],
        "fileName" => name,
        "mimeType" => "image/svg+xml"
      })

    {draft_file, context} =
      fetch_asset(context, %{
        "_tag" => "draft-workspace-file",
        "cwd" => World.project(context).root,
        "path" => name
      })

    {thread_file, context} =
      fetch_asset(context, %{"_tag" => "workspace-file", "threadId" => thread_id, "path" => name})

    Map.put(context, :svg_responses, %{
      "the draft" => {:picture, draft},
      "the message" => {:picture, timeline},
      "the attachment viewer" => {:download, viewer},
      "the file viewer of a draft" => {:picture, draft_file},
      "the file viewer of the thread" => {:picture, thread_file}
    })
  end

  # The MC's part: the bytes are the drawing as it was (so every client still draws
  # it, through an image decoder that runs no script), and no response could run it
  # as a document: each carries a sandbox with no `allow-scripts`, loads nothing, and
  # may not be sniffed into another type.
  step "the script does not run", context do
    for {where, {as, {status, headers, body}}} <- context.svg_responses do
      header = &(headers |> List.keyfind(&1, 0, {&1, nil}) |> elem(1))

      assert status == 200, "#{where}: #{status} #{body}"
      assert body == context.svg.bytes, "#{where} changed the drawing's bytes"
      assert header.("x-content-type-options") == "nosniff", where

      policy = header.("content-security-policy") || flunk("#{where} has no sandbox")
      assert policy =~ ~r/(^|;\s*)sandbox\s*(;|$)/, "#{where}: #{policy}"
      assert policy =~ "default-src 'none'", "#{where}: #{policy}"
      refute policy =~ "allow-scripts", "#{where}: #{policy}"

      case as do
        :picture -> assert header.("content-type") == "image/svg+xml", where
        :download -> assert header.("content-type") == "application/octet-stream", where
      end
    end

    context
  end

  # --- a message of only images (upstream #16480) ---------------------------------------

  step ~r/^the draft carries "(?<name>[^"]+)" and (?<text>no text|only a reference to it|a reference to "[^"]+"|"[^"]*")$/,
       %{args: [name, text]} = context do
    Map.put(context, :image_draft, %{name: name, text: text})
  end

  # Sent twice, as the composer sends it: to the open thread, and as the first message
  # of a new task (`orchestration.launchThread`). Each send uploads the image afresh, as
  # an upload is claimed into the thread its message goes to.
  step "the user sends it, in a thread or as a new task", context do
    context = World.providers(context)
    thread = World.current(context)

    {in_thread, context} =
      send_image_draft(context, thread, fn context, text, fields ->
        {{:ok, _}, context} =
          World.dispatch(context, World.message_command(context, thread, text, fields))

        context
      end)

    id = "th-new-task-#{System.unique_integer([:positive])}"

    {new_task, context} =
      send_image_draft(context, "New task", fn context, text, fields ->
        input = %{
          "commandId" => "cmd-launch-#{System.unique_integer([:positive])}",
          "threadId" => id,
          "projectId" => World.project(context).id,
          "title" => "New task",
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "workspaceStrategy" => %{"type" => "root"},
          "initialMessage" =>
            Map.merge(%{"messageId" => "msg-#{System.unique_integer([:positive])}"}, fields)
            |> Map.put("text", text)
        }

        {reply, context} = World.call(context, "orchestration.launchThread", input)
        assert {:ok, %{"threadId" => ^id}} = reply
        put_in(context, [:threads, "New task"], id)
      end)

    Map.put(context, :image_sends, [in_thread, new_task])
  end

  step ~r/^the agent receives (?<prompt>the prompt saying the user attached files without more text|the message unchanged)$/,
       %{args: [prompt]} = context do
    for send <- context.image_sends do
      opening =
        if prompt == "the message unchanged",
          do: send.said,
          else: @attachments_only <> "\n\n"

      assert String.starts_with?(send.received, opening),
             "#{send.thread}: the agent received #{inspect(send.received)}"

      assert send.received =~ ~s([Attached image "#{send.name}" is saved at: ),
             "#{send.thread}: the agent was not told where the image is"

      if prompt == "the message unchanged", do: refute(send.received =~ @attachments_only)
    end

    context
  end

  step "{string} stays attached to the message", %{args: [name]} = context do
    for send <- context.image_sends do
      message =
        context
        |> World.state(send.thread)
        |> HalC2.StreamState.list("message")
        |> Enum.find(&(&1["id"] == send.message_id))

      assert [%{"name" => ^name, "type" => "image"}] = message["attachments"]
      assert message["text"] == send.text, "#{send.thread}: the message does not read as typed"
    end

    context
  end

  # Uploads the draft's image, sends the draft with `dispatch`, waits until the provider
  # has the turn, and returns what was sent and what the provider read.
  defp send_image_draft(context, thread, dispatch) do
    %{name: name, text: draft} = context.image_draft
    bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>

    {%{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "image",
        "name" => name,
        "mimeType" => "image/png",
        "sizeBytes" => byte_size(bytes)
      })

    :ok = HalC2.Attachments.store(token, bytes)

    image = %{
      "type" => "image",
      "id" => id,
      "name" => name,
      "mimeType" => "image/png",
      "sizeBytes" => byte_size(bytes)
    }

    # The text, the context records its links point at, and how the provider reads it.
    {text, records, said} =
      case draft do
        "no text" ->
          {"", nil, ""}

        "only a reference to it" ->
          record = %{
            "contextId" => "img1",
            "kind" => "image",
            "attachmentId" => id,
            "name" => name,
            "mimeType" => "image/png",
            "sizeBytes" => byte_size(bytes)
          }

          {"![#{name}](hal-c2-context://v1/image/img1)", [record], "[Image: #{name}; ref=img1]"}

        "a reference to " <> file ->
          file = String.trim(file, ~s("))

          {"[#{file}](hal-c2-context://v1/mention/m1)",
           [%{"contextId" => "m1", "kind" => "mention", "path" => file}],
           "[Mention: #{file}; ref=m1]"}

        typed ->
          typed = String.trim(typed, ~s("))
          {typed, nil, typed}
      end

    message_id = "msg-#{System.unique_integer([:positive])}"

    fields =
      %{"messageId" => message_id, "attachments" => [image]}
      |> then(&if records, do: Map.put(&1, "context", %{"records" => records}), else: &1)

    before = length(World.provider_inputs(context))
    context = dispatch.(context, text, fields)

    World.await_state(context, thread, fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] not in ["starting", "queued"])
      )
    end)

    inputs = World.provider_inputs(context)
    assert length(inputs) == before + 1

    received =
      inputs |> List.last() |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join(& &1["text"])

    {%{
       thread: thread,
       name: name,
       text: text,
       said: said,
       message_id: message_id,
       received: received
     }, context}
  end

  defp attachment_resource(id, disposition),
    do: %{"_tag" => "attachment", "attachmentId" => id, "disposition" => disposition}

  defp fetch_asset(context, resource) do
    {%{"relativeUrl" => url}, context} =
      World.call!(context, "assets.createUrl", %{"resource" => resource})

    {Mc.request(context.mc, :get, url), context}
  end
end
