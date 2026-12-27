defmodule HalC2.Steps.Providers.AcpClientPolicy do
  @moduledoc """
  Steps for `features/providers/acp-registry.feature`: what the MC does for an agent that
  asks it to run a command or write a file, by the thread's mode and the user's approvals
  (`HalC2.Acp.ClientPolicy`). The agent is the scripted "acme" (`HalC2.Test.AcpScript`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.AcpScript

  alias HalC2.Test.AcpFixtures, as: Acp

  @policy "The active HAL-C2 runtime policy"
  @ask "Request permission with session/request_permission before retrying."

  # --- helpers -----------------------------------------------------------------------

  # The step `name` was refused, and is to be put to the user first.
  defp wants_approval!(ctx, name, what),
    do: assert(error(ctx, name)["message"] == "#{@policy} requires approval for #{what}. #{@ask}")

  defp forbidden!(ctx, name, what),
    do: assert(error(ctx, name)["message"] == "#{@policy} does not allow #{what}.")

  defp edit(name, path),
    do:
      permit(name, %{
        "kind" => "edit",
        "title" => "Edit #{Path.basename(path)}",
        "locations" => [%{"path" => path}]
      })

  defp command(name),
    do:
      permit(name, %{"kind" => "execute", "title" => "Run", "rawInput" => %{"command" => "make"}})

  # A command that leaves the file `ran` behind, waited for.
  defp ran(name),
    do: [create(name, "echo ran > #{name}"), on("#{name} exit", "wait_for_exit", name)]

  defp ran?(ctx, name), do: File.exists?(Path.join(root(ctx), name))

  defp ran!(ctx, name) do
    assert result(ctx, "#{name} exit")["exitCode"] == 0
    assert ran?(ctx, name)
  end

  defp chosen("for this turn"), do: "accept"
  defp chosen("for this session"), do: "acceptForSession"

  # What the user already did in `ctx.script`, then `steps`, in the same turn or the next.
  defp later(ctx, "in the same turn", steps, answers),
    do: run(ctx, ctx.script ++ steps, [ctx.decision | answers])

  defp later(ctx, "in the next turn", steps, answers),
    do: ctx |> run(ctx.script, [ctx.decision]) |> run(steps, answers)

  # --- the mode ----------------------------------------------------------------------

  step ~r/^the thread's mode (?<mode>only lets the agent read|lets it edit the workspace|gives full access|asks before acting)$/,
       %{args: [mode]} = context do
    case mode do
      "only lets the agent read" -> planning(context)
      "lets it edit the workspace" -> acme(context, "auto-accept-edits")
      "gives full access" -> acme(context, "full-access")
      "asks before acting" -> acme(context, "approval-required")
    end
  end

  step "the thread asks before acting", context do
    acme(context, "approval-required")
  end

  step ~r/^"acme" asks to (?<request>read or search files|edit a file|edit a file inside the workspace|edit a file outside the workspace|edit without saying which file|run a command|run a command or fetch from the network)$/,
       %{args: [request]} = context do
    file = Path.join(root(context), "notes.txt")
    File.write!(file, "as it was\n")
    outside = Path.join(Acp.dir(context), "notes.txt")
    File.write!(outside, "as it was\n")
    written = %{inside: File.read!(file), outside: File.read!(outside)}

    {steps, checked} =
      case request do
        "read or search files" ->
          {[
             ask("asked", "fs/read_text_file", %{"path" => file}),
             permit("search", %{"kind" => "search", "title" => "Search for notes"})
           ], :read}

        "edit without saying which file" ->
          {[ask("asked", "fs/write_text_file", %{"content" => "written\n"})], {:write, nil}}

        "edit a file outside the workspace" ->
          {[write("asked", outside)], {:write, outside}}

        "edit a file" <> _ ->
          # Told to ask the user first, the agent does, then tries again.
          {[write("asked", file)], {:write, file}}

        "run a command" ->
          {ran("asked"), {:run, ["asked"]}}

        "run a command or fetch from the network" ->
          {ran("asked") ++ ran("fetch"), {:run, ["asked", "fetch"]}}
      end

    Map.merge(run(context, steps), %{checked: checked, before: written, files: {file, outside}})
  end

  step ~r/^the request is (?<outcome>allowed|denied|put to the user)$/,
       %{args: [outcome]} = context do
    case {outcome, context.checked} do
      {"allowed", :read} ->
        assert result(context, "asked") == %{"content" => "as it was\n"}
        assert %{"outcome" => %{"outcome" => "selected"}} = result(context, "search")

      {"allowed", {:write, path}} ->
        assert result(context, "asked") == %{}
        assert File.read!(path) == "written\n"

      {"allowed", {:run, names}} ->
        for name <- names do
          ran!(context, name)
        end

      {"denied", {:write, path}} ->
        if path,
          do: forbidden!(context, "asked", "fs/write_text_file for '#{path}'"),
          else: assert(error(context, "asked")["code"] == -32602)

        untouched(context)

      {"denied", {:run, names}} ->
        for name <- names do
          forbidden!(context, name, "terminal/create")
          refute ran?(context, name)
        end

      {"put to the user", {:write, path}} ->
        wants_approval!(context, "asked", "fs/write_text_file for '#{path}'")
        untouched(context)
        ctx = run(context, [edit("ask", path), write("again", path)], ["accept"])
        assert [%{"requestKind" => "file-change", "prompt" => "Edit notes.txt"}] = ctx.approvals
        assert result(ctx, "again") == %{}
        assert File.read!(path) == "written\n"
    end

    context
  end

  defp untouched(%{files: {inside, outside}, before: before}),
    do: assert(before == %{inside: File.read!(inside), outside: File.read!(outside)})

  step ~r/^"acme" asks the client to (?<operation>write the file|read the file|run a command)(?: "(?<path>[^"]+)")? and the thread's mode (?<stops>wants the user asked|forbids it)$/,
       %{args: [operation, path, stops]} = context do
    step =
      case operation do
        "write the file" -> write("asked", path)
        "read the file" -> ask("asked", "fs/read_text_file", %{"path" => path})
        "run a command" -> create("asked", "echo ran > asked")
      end

    mode = %{"wants the user asked" => "approval-required", "forbids it" => "auto-accept-edits"}
    ctx = context |> acme(mode[stops]) |> run([step])
    refute ran?(ctx, "asked")
    ctx
  end

  # --- how long an approval lasts ----------------------------------------------------

  step ~r/^the user approved an edit of a file by "acme" (?<choice>for this turn|for this session)$/,
       %{args: [choice]} = context do
    ctx = acme(context, "approval-required")
    file = Path.join(root(ctx), "plan.md")

    Map.merge(ctx, %{
      file: file,
      script: [edit("first", file), write("first write", file, "first\n")],
      decision: chosen(choice)
    })
  end

  step ~r/^"acme" asks to edit that file again (?<later>in the same turn|in the next turn)$/,
       %{args: [later]} = context do
    again = [
      write("unasked", context.file, "unasked\n"),
      edit("again", context.file),
      write("again write", context.file, "again\n")
    ]

    # The user accepts whatever they are asked; the step after checks what that was.
    ctx = later(context, later, again, :accept)
    assert result(ctx, "first write") == %{}
    assert result(ctx, "again write") == %{}
    assert File.read!(ctx.file) == "again\n"

    approvals = if later == "in the same turn", do: tl(ctx.approvals), else: ctx.approvals
    ctx = Map.put(ctx, :asked, approvals)
    Map.put(ctx, :asked_again, fn -> asked_again!(ctx) end)
  end

  # "the user is asked again" is a step of `permission_modes_steps.exs`.
  defp asked_again!(ctx) do
    assert [%{"requestKind" => "file-change", "prompt" => "Edit plan.md"}] = ctx.asked
    wants_approval!(ctx, "unasked", "fs/write_text_file for '#{ctx.file}'")
  end

  step "the user is not asked again", context do
    assert context.asked == []
    assert result(context, "unasked") == %{}
    context
  end

  step ~r/^the user approved a command of "acme" (?<choice>for this turn|for this session)$/,
       %{args: [choice]} = context do
    Map.merge(context, %{script: [command("first")], decision: chosen(choice)})
  end

  step ~r/^"acme" asks the client to run a command in a terminal (?<later>in the same turn|in the next turn)$/,
       %{args: [later]} = context do
    later(context, later, ran("asked"), [])
  end

  step ~r/^the command is (?<outcome>run|refused until the user approves one)$/,
       %{args: [outcome]} = context do
    case outcome do
      "run" ->
        ran!(context, "asked")

      "refused until the user approves one" ->
        wants_approval!(context, "asked", "terminal/create")
        refute ran?(context, "asked")
        context |> run([command("again") | ran("approved")], ["accept"]) |> ran!("approved")
    end

    context
  end

  step "the user approved a file change for which {string} named no files",
       %{args: [_]} = context do
    unnamed = permit("first", %{"kind" => "edit", "title" => "Edit"})
    Map.merge(context, %{script: [unnamed], decision: "accept"})
  end

  step "{string} writes any file through the client in the same turn", %{args: [_]} = context do
    files = [Path.join(root(context), "any.txt"), Path.join(Acp.dir(context), "other.txt")]
    writes = for file <- files, do: write(file, file)
    ctx = later(context, "in the same turn", writes ++ ran("command"), [])
    Map.put(ctx, :written, files)
  end

  # "/w" is the thread's workspace.
  step ~r/^the user approved a change by "acme" to the folder "\/w\/(?<folder>[^"]+)"$/,
       %{args: [folder]} = context do
    path = Path.join(root(context), folder)
    File.mkdir_p!(path)
    Map.merge(context, %{script: [edit("first", path)], decision: "acceptForSession"})
  end

  step ~r/^"acme" writes "\/w\/(?<file>[^"]+)" through the client$/, %{args: [file]} = context do
    path = Path.join(root(context), file)
    ctx = later(context, "in the same turn", [write(path, path)], [])
    Map.put(ctx, :written, [path])
  end

  step "the write is carried out without asking again", context do
    # The one approval is the user's from before (`run/3` fails on any other).
    assert length(context.approvals) == 1

    for path <- context.written do
      assert result(context, path) == %{}
      assert File.read!(path) == "written\n"
    end

    context
  end

  step "the approval does not let {string} run commands through the client",
       %{args: [_]} = context do
    wants_approval!(context, "command", "terminal/create")
    refute ran?(context, "command")
    context
  end

  # The approval of the folder still holds in the turn that tries this.
  step ~r/^a write to "\/w\/(?<file>[^"]+)" is refused until the user approves it$/,
       %{args: [file]} = context do
    [approved] = context.written
    path = Path.join(root(context), file)

    ctx =
      run(
        context,
        [
          write("covered", approved),
          write("asked", path),
          edit("ask", path),
          write("again", path)
        ],
        ["accept"]
      )

    assert result(ctx, "covered") == %{}
    wants_approval!(ctx, "asked", "fs/write_text_file for '#{path}'")
    assert result(ctx, "again") == %{}
    assert File.read!(path) == "written\n"
    ctx
  end

  # --- what an approval is for -------------------------------------------------------

  @described %{
    "running something" => ["execute"],
    "reading, searching or fetching" => ["read", "search", "fetch"],
    "editing, deleting or moving" => ["edit", "delete", "move"],
    "something it does not name" => [nil, "other", "think"]
  }

  step ~r/^"acme" asks permission for a tool it describes as (?<described>.+)$/,
       %{args: [described]} = context do
    asks =
      for {kind, n} <- Enum.with_index(@described[described]) do
        call = %{"title" => "Tool #{n}", "locations" => [%{"path" => "notes-#{n}.txt"}]}
        permit("ask #{n}", if(kind, do: Map.put(call, "kind", kind), else: call))
      end

    ctx =
      context |> acme("approval-required") |> run(asks, List.duplicate("decline", length(asks)))

    assert length(ctx.approvals) == length(asks)
    # For the kinds `opencode_steps.exs` has the step of.
    Map.put(ctx, :approved_kind, &kind!(ctx, &1))
  end

  defp kind!(ctx, kind) do
    for approval <- ctx.approvals, do: assert(approval["requestKind"] == kind)
    requests = HalC2.StreamState.list(Acp.stream(thread(ctx)), "runtime-request")
    assert length(requests) == length(ctx.approvals)
    for request <- requests, do: assert(request["kind"] == kind)
    ctx
  end

  step "the user is asked to approve reading a file", context do
    kind!(context, "file-read")
  end

  step "{string} asks permission for a tool", %{args: [_]} = context do
    asks = [
      permit("command", %{
        "kind" => "execute",
        "title" => "Build it",
        "rawInput" => %{"command" => "make all"}
      }),
      permit("title", %{"kind" => "other", "title" => "Look at the weather"}),
      permit("neither", %{"kind" => "other"})
    ]

    context |> acme("approval-required") |> run(asks, ~w(accept accept accept))
  end

  step "the approval names the tool's command when it has one, and its title otherwise",
       context do
    assert ["make all", "Look at the weather", _] = Enum.map(context.approvals, & &1["prompt"])
    context
  end

  step "an approval for a tool with neither names the agent's session", context do
    [%{"params" => %{"sessionId" => session}} | _] =
      Acp.requests(context, "acme", "session/prompt")

    assert List.last(context.approvals)["prompt"] == "Session #{session}"
    context
  end

  step "{string} announced it will run {string}", %{args: [_, line]} = context do
    ctx = acme(context)
    ["python3", script] = String.split(line)
    File.write!(Path.join(root(ctx), script), "open('built', 'w').write('built')\n")
    call = %{"kind" => "execute", "title" => "Build", "rawInput" => %{"command" => line}}
    Map.merge(ctx, %{announced: call, line: line})
  end

  step "{string} asks permission naming only that tool call", %{args: [_]} = context do
    [program | args] = String.split(context.line)

    ctx =
      start(context, [
        permit("ask", context.announced, bare: true),
        ask("build", "terminal/create", %{"command" => program, "args" => args}),
        on("built", "wait_for_exit", "build")
      ])

    Map.put(ctx, :approval, await_approval(ctx))
  end

  step "the user is asked to approve running {string}", %{args: [line]} = context do
    assert %{"requestKind" => "command", "prompt" => ^line} = context.approval
    refute File.exists?(Path.join(root(context), "built"))
    context
  end

  step "once the user approves, {string} can run it in a terminal", %{args: [_]} = context do
    answer(context, ["accept"])
    ctx = Map.put(context, :answers, told(context))
    assert result(ctx, "built")["exitCode"] == 0
    assert File.read!(Path.join(root(ctx), "built")) == "built"
    ctx
  end

  # --- files through the client ------------------------------------------------------

  step ~r/^the thread lets "acme" (?<may>edit files|edit only the workspace|read and edit files)$/,
       %{args: [may]} = context do
    acme(
      context,
      if(may == "edit only the workspace", do: "auto-accept-edits", else: "full-access")
    )
  end

  step "{string} writes a workspace file in a folder that does not exist yet",
       %{args: [_]} = context do
    file = Path.join(root(context), "new/deeper/notes.txt")
    refute File.exists?(Path.join(root(context), "new"))
    context |> run([write("asked", file)]) |> Map.put(:file, file)
  end

  step "the folder and the file are created", context do
    assert result(context, "asked") == %{}
    assert File.read!(context.file) == "written\n"
    context
  end

  step "the workspace holds a link whose target no longer exists", context do
    outside = Path.join(Acp.dir(context), "gone")
    link = Path.join(root(context), "link")
    File.ln_s!(outside, link)
    Map.merge(context, %{dangling: link, outside: outside})
  end

  step ~r/^"acme" asks to (?:edit a file through that link|write through that link)$/, context do
    # The link to a folder outside is `antigravity_steps.exs`'s.
    through = context[:dangling] || Path.join(root(context), "link/notes.txt")
    inside = Path.join(root(context), "notes.txt")
    beyond = Path.join(Acp.dir(context), "notes.txt")
    for file <- [inside, beyond], do: File.write!(file, "as it was\n")
    before = %{inside: File.read!(inside), outside: File.read!(beyond)}
    listing = File.ls(context.outside)

    ctx = run(context, [write("asked", through)])
    assert File.ls(context.outside) == listing
    Map.merge(ctx, %{checked: {:write, through}, before: before, files: {inside, beyond}})
  end

  # A folder in the file's place: the file system refuses both, whoever runs the tests.
  step ~r/^"acme" asks the client to (?<operation>read|write) "\/w\/(?<file>[^"]+)" and the file system refuses$/,
       %{args: [operation, file]} = context do
    path = Path.join(root(context), file)
    File.mkdir_p!(path)

    run(context, [
      if(operation == "read",
        do: ask("asked", "fs/read_text_file", %{"path" => path}),
        else: write("asked", path)
      )
    ])
  end

  # --- the user's answer ---------------------------------------------------------------

  step "{string} asks for an approval and offers the choices allow once, allow always and reject once",
       %{args: [_]} = context do
    ctx = acme(context, "approval-required")

    Map.merge(ctx, %{
      script: [edit("ask", Path.join(root(ctx), "notes.txt"))],
      approve: &answered(&1, "accept"),
      cancel: &answered(&1, "cancel")
    })
  end

  # "the user approves it" and "the user cancels it" are steps of `office_steps.exs` and
  # `common_steps.exs`, which call `context.approve` and `context.cancel`.
  step ~r/^the user (?<answers>approves it for the session|declines it)$/,
       %{args: [answers]} = context do
    decisions = %{"approves it for the session" => "acceptForSession", "declines it" => "decline"}
    answered(context, decisions[answers])
  end

  defp answered(context, decision) do
    ctx = start(context, context.script)
    await_approval(ctx)
    answer(ctx, [decision])
    Map.put(ctx, :answers, told(ctx))
  end

  step ~r/^"acme" is told (?<choice>its allow once choice|its allow always choice|its reject once choice|that the request was cancelled)$/,
       %{args: [choice]} = context do
    outcome =
      case choice do
        "its allow once choice" -> %{"outcome" => "selected", "optionId" => "once"}
        "its allow always choice" -> %{"outcome" => "selected", "optionId" => "always"}
        "its reject once choice" -> %{"outcome" => "selected", "optionId" => "no"}
        "that the request was cancelled" -> %{"outcome" => "cancelled"}
      end

    assert result(context, "ask")["outcome"] == outcome
    context
  end
end
