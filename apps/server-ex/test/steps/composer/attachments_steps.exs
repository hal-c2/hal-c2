defmodule HalC2.Steps.Composer.Attachments do
  @moduledoc "Steps for `features/composer/attachments.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Documents
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # What the agent reads for a message of images and no words (upstream #16480).
  @attachments_only "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]"

  # A drawing that would run a script twice over, by its `<script>` and its `onload`,
  # if it were ever opened as a document of the MC's origin.
  @scripted_svg ~s{<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8" onload="alert(1)">} <>
                  ~s{<script>alert(2)</script><circle cx="4" cy="4" r="4"/></svg>}

  # A drawing with nothing but a drawing in it.
  @drawing ~s{<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">} <>
             ~s{<circle cx="4" cy="4" r="4" fill="#0f0"/></svg>}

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

  # --- an SVG (upstream #21355) ------------------------------------------------------

  # Choosing, pasting and dropping a drawing are one upload to the MC, of an image whose
  # type it takes rather than refusing as an image it cannot show.
  step ~r/^the user (?:chooses|pastes|drops) "(?<name>[^"]+)" to attach$/,
       %{args: [name]} = context do
    {reply, context} =
      World.call(context, "attachments.createUploadUrl", %{
        "type" => "image",
        "name" => name,
        "mimeType" => "image/svg+xml",
        "sizeBytes" => byte_size(@drawing)
      })

    assert {:ok, %{"attachmentId" => id, "relativeUrl" => url}} = reply,
           "the MC refused #{name}: #{inspect(reply)}"

    assert {204, _, _} = Mc.request(context.mc, :post, url, body: @drawing)

    Map.put(context, :svg_draft, %{
      name: name,
      attachment: %{
        "type" => "image",
        "id" => id,
        "name" => name,
        "mimeType" => "image/svg+xml",
        "sizeBytes" => byte_size(@drawing)
      }
    })
  end

  # Sent, since what the agent is given is the other half of this: the message keeps the
  # drawing as a picture a client draws (its asset URL serves the bytes as they were,
  # as `image/svg+xml`), and the provider is handed no picture of it at all.
  step "{string} is attached as a file showing a picture of the drawing",
       %{args: [name]} = context do
    %{attachment: attachment} = context.svg_draft
    context = World.providers(context)
    thread = World.current(context)
    command = World.message_command(context, thread, "look", %{"attachments" => [attachment]})

    settled =
      &(&1
        |> HalC2.StreamState.list("run")
        |> Enum.count(fn run -> run["status"] not in ["starting", "queued"] end))

    settled_before = settled.(World.state(context, thread))
    before = length(World.provider_inputs(context))
    {{:ok, _}, context} = World.dispatch(context, command)
    World.await_state(context, thread, &(settled.(&1) > settled_before))

    inputs = World.provider_inputs(context)
    assert length(inputs) == before + 1
    items = List.last(inputs)

    [claimed] =
      context
      |> World.state(thread)
      |> HalC2.StreamState.list("message")
      |> Enum.find(&(&1["id"] == command["messageId"]))
      |> Map.fetch!("attachments")

    assert %{"type" => "image", "name" => ^name, "mimeType" => "image/svg+xml"} = claimed

    {{status, headers, body}, context} =
      fetch_asset(context, attachment_resource(claimed["id"], "inline"))

    assert status == 200, "the picture answered #{status}: #{body}"
    assert body == @drawing, "the picture is not the drawing as it was"

    assert List.keyfind(headers, "content-type", 0) == {"content-type", "image/svg+xml"},
           "the picture is not served as a drawing: #{inspect(headers)}"

    refute Enum.any?(items, &(&1["type"] == "image")),
           "the drawing was given to the provider as a picture, not as a file"

    received = items |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join(& &1["text"])
    Map.put(context, :received, received)
  end

  step "the agent receives its saved path", context do
    %{name: name} = context.svg_draft

    assert [_, path] =
             Regex.run(
               ~r/\[Attached image "#{Regex.escape(name)}" is saved at: ([^\]]+)\]/,
               context.received
             ),
           "the agent was not told where #{name} is: #{context.received}"

    assert File.read!(path) == @drawing, "#{path} is not the drawing"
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

  # --- documents (upstream #21458) ---------------------------------------------------

  @left_out "[The rest of this document's text was left out"

  step ~r/^the user sends a message with "(?<name>[^"]+)" attached$/, %{args: [name]} = context do
    phrase = "#{name} says the launch is on Friday"
    context |> send_document(name, Documents.saying(name, phrase)) |> Map.put(:phrase, phrase)
  end

  step "the agent is told where {string} is and where its text is", %{args: [name]} = context do
    {path, sidecar} = attached(context, name)
    assert File.exists?(path)
    assert sidecar, "the agent was not told where the text of #{name} is: #{context.received}"
    Map.put(context, :document_text, File.read!(sidecar))
  end

  step "the text holds what {string} says", context do
    assert context.document_text =~ context.phrase
    context
  end

  step ~r/^the user sends a message with a "(?<name>[^"]+)" saved by TextEdit attached$/,
       %{args: [name]} = context do
    send_document(context, name, textedit_rtf())
  end

  step "the agent reads each of its paragraphs on its own line", context do
    assert document_text(context, "letter.rtf") ==
             "Dear team,\nThe fee is now $700.\nSee you Friday."

    context
  end

  step "a file with Windows line endings gives one line break per paragraph, not two", context do
    context =
      send_document(context, "letter-crlf.rtf", String.replace(textedit_rtf(), "\n", "\r\n"))

    assert document_text(context, "letter-crlf.rtf") ==
             "Dear team,\nThe fee is now $700.\nSee you Friday."

    context
  end

  step ~r/^the user sends a message with a "(?<name>[^"]+)" holding (?<hidden>.+) attached$/,
       %{args: [name, hidden]} = context do
    body =
      case hidden do
        ~s(the tracked change "Fee ~~$500~~ $700") ->
          ~s(<w:p><w:r><w:t xml:space="preserve">Fee </w:t></w:r><w:del><w:r><w:delText>$500</w:delText></w:r></w:del><w:ins><w:r><w:t>$700</w:t></w:r></w:ins></w:p>)

        ~s(a table of contents line "Intro" on page 3) ->
          ~s(<w:p><w:hyperlink><w:r><w:t>Intro</w:t></w:r><w:r><w:fldChar w:fldCharType="begin"/></w:r>) <>
            ~s(<w:r><w:instrText xml:space="preserve"> PAGEREF _Toc1 \\h </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>) <>
            ~s(<w:r><w:t xml:space="preserve"> 3</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:hyperlink></w:p>)

        ~s(a paragraph "Fee $700" set with a tab stop on the ruler) ->
          ~s(<w:p><w:pPr><w:tabs><w:tab w:val="left" w:pos="720"/></w:tabs></w:pPr><w:r><w:t>Fee $700</w:t></w:r></w:p>)

        "the text box " <> box ->
          text_box(String.trim(box, ~s(")), "Deadline moved to Friday") <>
            text_box(nil, "Only older readers see this")
      end

    send_document(context, name, Documents.docx(body))
  end

  step "the agent's text for {string} reads {string}", %{args: [name, text]} = context do
    assert String.trim(document_text(context, name)) == text
    context
  end

  step "the agent's text for {string} holds {string} once", %{args: [name, text]} = context do
    assert context |> document_text(name) |> String.split(text) |> length() == 2
    context
  end

  step "text a document keeps only for older readers still reaches the agent", context do
    assert document_text(context, "plan.docx") =~ "Only older readers see this"
    context
  end

  step ~r/^the user sends a message with a damaged "(?<name>[^"]+)" attached$/,
       %{args: [name]} = context do
    send_document(context, name, "PK\x03\x04 the rest of this document is lost")
  end

  # An OLE compound file as legacy Office writes it: the signature, then words in UTF-16.
  step ~r/^the user sends a message with a legacy Office "(?<name>[^"]+)" attached$/,
       %{args: [name]} = context do
    words =
      :unicode.characters_to_binary(
        "#{name} says the launch is on Friday",
        :utf8,
        {:utf16, :little}
      )

    send_document(context, name, <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1>> <> words)
  end

  step "the agent is told where {string} is", %{args: [name]} = context do
    {path, sidecar} = attached(context, name)
    assert File.exists?(path)
    context |> Map.put(:document_path, path) |> Map.put(:sidecar, sidecar)
  end

  step "the agent is not given text for it", context do
    assert context.sidecar == nil
    refute File.exists?(context.document_path <> ".txt")
    context
  end

  step ~r/^the user sends a message with a "(?<name>[^"]+)" whose sheets are larger than the agent is given$/,
       %{args: [name]} = context do
    rows =
      Enum.map_join(
        1..10_050,
        &~s(<row r="#{&1}"><c r="A#{&1}" t="inlineStr"><is><t>row #{&1}</t></is></c></row>)
      )

    send_document(context, name, Documents.xlsx(rows))
  end

  step "the agent's text for {string} ends where the limit was reached",
       %{args: [name]} = context do
    text = document_text(context, name)
    assert text =~ "row 10000\n"
    refute text =~ "row 10001"
    assert [_, notice] = String.split(text, "row 10000\n\n\n")
    assert String.starts_with?(notice, @left_out)
    Map.put(context, :document_text, text)
  end

  step "it says once that the rest was left out", context do
    assert context.document_text |> String.split(@left_out) |> length() == 2
    context
  end

  step "the user sends an RTF document with zero-width joiners, non-joiners and left-to-right and right-to-left marks",
       context do
    send_document(context, "marks.rtf", "{\\rtf1\\ansi a\\zwj b\\zwnj c\\ltrmark d\\rtlmark e}")
  end

  step "the agent receives those characters in their original positions", context do
    assert document_text(context, "marks.rtf") == "a‍b‌c‎d‏e"
    context
  end

  step "the user attaches a Word document with a non-breaking hyphen in {string}",
       %{args: [word]} = context do
    [before, rest] = String.split(word, "‑")

    body =
      ~s(<w:p><w:r><w:t>#{before}</w:t><w:noBreakHyphen/><w:t>#{rest}</w:t></w:r></w:p>)

    send_document(context, "plan.docx", Documents.docx(body))
  end

  step "the agent receives {string} with the hyphen intact", %{args: [word]} = context do
    assert String.trim(document_text(context, "plan.docx")) == word
    context
  end

  step "the user attaches an XLSX sheet containing the escaped literal {string}",
       %{args: [escaped]} = context do
    rows = ~s(<row r="1"><c r="A1" t="s"><v>0</v></c></row>)
    send_document(context, "budget.xlsx", Documents.xlsx(rows, [escaped]))
  end

  step "the agent reads the literal {string} in that cell", %{args: [literal]} = context do
    assert document_text(context, "budget.xlsx") == "## Budget\n#{literal}\n"
    context
  end

  step "the user attaches an XLSX sheet with true and false boolean cells", context do
    rows =
      ~s(<row r="1"><c r="A1" t="b"><v>1</v></c><c r="B1" t="b"><v>0</v></c><c r="C1"><v>1</v></c></row>)

    send_document(context, "budget.xlsx", Documents.xlsx(rows))
  end

  step "the agent reads {string} and {string} in those cells", %{args: [yes, no]} = context do
    assert document_text(context, "budget.xlsx") == "## Budget\n#{yes}\t#{no}\t1\n"
    context
  end

  step "the user sends an OpenDocument presentation with a phrase split by XML indentation and an explicit line break after it",
       context do
    body = """
    <office:presentation>
      <draw:page draw:name="Review">
        <draw:frame><draw:text-box>
          <text:p>Quarterly
            review<text:line-break/>
            next steps</text:p>
        </draw:text-box></draw:frame>
      </draw:page>
    </office:presentation>
    """

    send_document(context, "review.odp", Documents.odf(body))
  end

  step "the agent reads the phrase with a single space and the line break after it", context do
    assert document_text(context, "review.odp") == "## Review\nQuarterly review\nnext steps\n"
    context
  end

  # TextEdit ends each paragraph with a backslash and a line break.
  defp textedit_rtf do
    """
    {\\rtf1\\ansi\\ansicpg1252\\cocoartf2761
    {\\fonttbl\\f0\\fswiss\\fcharset0 Helvetica;}
    {\\colortbl;\\red255\\green255\\blue255;}
    \\pard\\tx566\\pardirnatural\\partightenfactor0

    \\f0\\fs24 \\cf0 Dear team,\\
    The fee is now $700.\\
    See you Friday.}
    """
  end

  # A Word text box as Word keeps it: for current readers (`choice`, none when nil) and
  # again for older ones (`fallback`).
  defp text_box(choice, fallback) do
    box = &"<w:txbxContent>#{Documents.docx_paragraph(&1)}</w:txbxContent>"
    drawing = if choice, do: "<w:drawing>#{box.(choice)}</w:drawing>", else: "<w:drawing/>"

    "<w:p><w:r><mc:AlternateContent><mc:Choice Requires=\"wps\">#{drawing}</mc:Choice>" <>
      "<mc:Fallback><w:pict>#{box.(fallback)}</w:pict></mc:Fallback></mc:AlternateContent></w:r></w:p>"
  end

  # Uploads `bytes` as the file `name`, sends a message with it, and keeps what the
  # provider read of the turn as `:received`.
  defp send_document(context, name, bytes) do
    context = World.providers(context)
    thread = World.current(context)

    {%{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "file",
        "name" => name,
        "mimeType" => "application/octet-stream",
        "sizeBytes" => byte_size(bytes)
      })

    :ok = HalC2.Attachments.store(token, bytes)

    file = %{
      "type" => "file",
      "id" => id,
      "name" => name,
      "mimeType" => "application/octet-stream",
      "sizeBytes" => byte_size(bytes)
    }

    before = length(World.provider_inputs(context))

    settled =
      &(&1
        |> HalC2.StreamState.list("run")
        |> Enum.count(fn run -> run["status"] not in ["starting", "queued"] end))

    settled_before = settled.(World.state(context, thread))

    {{:ok, _}, context} =
      World.dispatch(
        context,
        World.message_command(context, thread, "read this", %{"attachments" => [file]})
      )

    World.await_state(context, thread, &(settled.(&1) > settled_before))

    inputs = World.provider_inputs(context)
    assert length(inputs) == before + 1

    received =
      inputs |> List.last() |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join(& &1["text"])

    Map.put(context, :received, received)
  end

  # Where the agent was told the file `name` is, and where its text is (nil if it was not).
  defp attached(context, name) do
    pattern =
      ~r/\[Attached file "#{Regex.escape(name)}" is saved at: (.+?)(?: \(text extracted to: (.+?)\))?\]/

    case Regex.run(pattern, context.received) do
      [_, path] -> {path, nil}
      [_, path, sidecar] -> {path, sidecar}
      nil -> flunk("the agent was not told where #{name} is: #{context.received}")
    end
  end

  defp document_text(context, name) do
    {_path, sidecar} = attached(context, name)
    assert sidecar, "the agent was not told where the text of #{name} is"
    File.read!(sidecar)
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
