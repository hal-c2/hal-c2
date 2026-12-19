defmodule HalC2.Steps.Plugins.LjosStudio do
  @moduledoc """
  Steps for `features/plugins/ljos-studio.feature`, on the real package in the
  repository's `plugins/ljos-studio`, installed into the MC's plugins directory as
  a user would install it (or shipped bundled, for the bundled scenario), with
  `test/support/fake_studio.py` as the `studio` program: CI has no Ljós Studio.

  What an agent session gets is what the Codex and Claude runtimes ask for as a
  session starts, `HalC2.Mcp.Connectors.for_thread/1`; what the Studio page shows
  and does goes through `plugins.call`, as the page's calls do.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "ljos-studio"
  @connector "plugin:ljos-studio:ljos-studio"
  @package Path.expand("../../../../../plugins/ljos-studio", __DIR__)
  @fake Path.expand("../../support/fake_studio.py", __DIR__)
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)
  @on %{
    "codex" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
    "claudeAgent" => %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-5-5"}
  }

  # --- the plugin ---------------------------------------------------------------------

  step "the MC ships the bundled Ljós Studio plugin", context do
    root = Path.join(context.mc.home, "bundled")

    saved =
      Map.new([:bundled_packages, :bundled_packages_dir, :bundled_plugins], fn key ->
        {key, Application.fetch_env(:hal_c2, key)}
      end)

    ExUnit.Callbacks.on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages_dir, root)
    Application.put_env(:hal_c2, :bundled_packages, [@id])

    dir = Path.join(root, @id)
    File.mkdir_p!(root)
    File.rm_rf!(dir)
    File.cp_r!(@package, dir)
    context |> Fixtures.ensure() |> Map.put(:plugin, @id)
  end

  step "an MC running the Ljós Studio plugin with Studio installed", context do
    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)

    studio = studio(context.mc.home)
    context = context |> Fixtures.ensure() |> Fixtures.rescan()
    Mc.ensure(HalC2.Mcp)

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"studioProgram" => studio}
      })

    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(@id)
    Map.put(context, :studio, studio)
  end

  step "the Ljós Studio plugin lets agents {string} only", %{args: [caps]} = context do
    save(context, %{"agentAccess" => caps})
  end

  step "Studio is not installed on the MC's machine", context do
    # An absolute path that is not a program never falls back to the PATH.
    save(context, %{"studioProgram" => Path.join(context.mc.home, "no-studio")})
  end

  # --- projects and threads -----------------------------------------------------------

  step "a Studio project {string}", %{args: [title]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root
    File.write!(Path.join(root, "Main.qml"), "import QtQuick\nItem {}\n")
    context
  end

  step "a Codex thread {string} and a Claude thread {string} in the Studio project {string}",
       %{args: [codex, claude, project]} = context do
    context
    |> World.create_thread(codex, project, %{"modelSelection" => @on["codex"]})
    |> World.create_thread(claude, project, %{"modelSelection" => @on["claudeAgent"]})
  end

  step "a Codex thread {string} in the Studio project {string} working in a worktree of it",
       %{args: [title, project]} = context do
    root = World.project(context, project).root
    worktree = Path.join(context.mc.home, "worktrees/#{title}")
    World.git!(root, ["worktree", "add", "-q", "-b", "studio-#{title}", worktree])

    context
    |> World.create_thread(title, project, %{
      "modelSelection" => @on["codex"],
      "worktreePath" => worktree,
      "branch" => "studio-#{title}"
    })
    |> Map.put(:worktree, worktree)
  end

  step "the Studio project {string} turned off the MCP connector {string}",
       %{args: [project, id]} = context do
    project_id = World.project(context, project).id
    {settings, version} = HalC2.Settings.get()
    overrides = Map.get(settings, "projectSettingsOverrides", %{})

    settings =
      Map.put(
        settings,
        "projectSettingsOverrides",
        Map.put(overrides, project_id, %{"disabledMcpConnectors" => [id]})
      )

    {:ok, _} = HalC2.Settings.put(settings, version)
    context
  end

  # --- what agents get ----------------------------------------------------------------

  step "the agent of {string} gets Studio's server in the folder of {string}",
       %{args: [title, project]} = context do
    server = server!(context, title)
    assert List.last(server_args(server)) == World.project(context, project).root
    context
  end

  step "the agent of {string} gets Studio's server in that worktree",
       %{args: [title]} = context do
    assert List.last(server_args(server!(context, title))) == context.worktree
    context
  end

  step "Studio's server lets agents edit, write files and run previews", context do
    for title <- Map.keys(context.threads) do
      assert caps(server!(context, title)) == "inspect,mutate,fs,run"
    end

    context
  end

  step "Studio's server lets the agent of {string} only look", %{args: [title]} = context do
    assert caps(server!(context, title)) == "inspect"
    context
  end

  step "the agent of {string} gets no Studio server", %{args: [title]} = context do
    connectors = HalC2.Mcp.Connectors.for_thread(World.thread_id(context, title))
    refute Enum.any?(connectors, &(&1.id == @connector))
    context
  end

  step "the Studio page says Studio is not installed, with how to install it", context do
    status = page!(context, "status", %{})
    assert status["studio"] == nil
    assert status["install"] =~ "mise run install"
    assert status["install"] =~ "cargo install"

    project = context.projects |> Map.values() |> hd()
    overview = page!(context, "overview", %{"projectId" => project.id})
    assert overview["problem"] =~ "not installed"
    assert overview["pins"] == []
    context
  end

  # --- what the page shows ------------------------------------------------------------

  step "{string} has a DESIGN.md with the colour {string} {string} and the spacing {string} {string}",
       %{args: [project, colour, hex, spacing, size]} = context do
    root = World.project(context, project).root

    File.write!(Path.join(root, "DESIGN.md"), """
    # Design

    ## Colors

    | Token | CSS Variable | Value | Use | Source |
    | --- | --- | --- | --- | --- |
    | `#{colour}` | `--color-primary` | `#{hex}` | Buttons | Theme.qml |

    ## Spacing

    | Token | Value |
    | --- | --- |
    | `#{spacing}` | `#{size}` |
    """)

    context
  end

  step "{string} has an open pin {string} on {string} line {int} saying {string}",
       %{args: [project, id, doc, line, text]} = context do
    pin(context, project, id, doc, line, text, false)
  end

  step "{string} has a resolved pin {string} on {string} line {int} saying {string}",
       %{args: [project, id, doc, line, text]} = context do
    pin(context, project, id, doc, line, text, true)
  end

  step "the Studio page opens {string}", %{args: [project]} = context do
    overview = page!(context, "overview", %{"projectId" => World.project(context, project).id})
    assert overview["problem"] == nil
    Map.put(context, :overview, overview)
  end

  step "it shows the token {string} with the value {string} under {string}",
       %{args: [name, value, group]} = context do
    groups = context.overview["tokens"]["groups"]
    assert %{"tokens" => tokens} = Enum.find(groups, &(&1["group"] == group))
    assert %{"values" => values} = Enum.find(tokens, &(&1["name"] == name))
    assert %{"label" => "Value", "value" => ^value} = Enum.find(values, &(&1["label"] == "Value"))
    context
  end

  step "it shows the pin {string} open on {string} line {int}",
       %{args: [id, doc, line]} = context do
    assert %{"doc" => ^doc, "line" => ^line, "resolved" => false} = shown_pin(context, id)
    context
  end

  step "it shows the pin {string} resolved", %{args: [id]} = context do
    assert %{"resolved" => true} = shown_pin(context, id)
    context
  end

  step "it counts {int} open pin", %{args: [count]} = context do
    assert context.overview["openPins"] == count
    context
  end

  step "it lists the document {string}", %{args: [doc]} = context do
    assert doc in context.overview["documents"]
    context
  end

  # --- what the page does -------------------------------------------------------------

  step "the Studio page hands the pins of {string} to an agent", %{args: [project]} = context do
    fake_codex()

    answer =
      page!(context, "handPins", %{"projectId" => World.project(context, project).id})

    assert answer["pins"] == 1
    Map.put(context, :handed, answer["threadId"])
  end

  step "a thread {string} starts in {string}", %{args: [title, project]} = context do
    project_id = World.project(context, project).id
    thread = World.await_row(context.handed, &(&1["title"] == title))
    assert thread["projectId"] == project_id
    assert %{"id" => @id, "kind" => "pins"} = thread["plugin"]
    context
  end

  step "its first message names the pin {string} and {string}", %{args: [id, text]} = context do
    message = first_message(context)
    assert message =~ id
    assert message =~ text
    context
  end

  step "its first message does not name the pin {string}", %{args: [id]} = context do
    refute first_message(context) =~ "- #{id} ("
    context
  end

  step "the Studio page exports {string} of {string} as a {string} deck",
       %{args: [entry, project, format]} = context do
    input = %{
      "projectId" => World.project(context, project).id,
      "entry" => entry,
      "format" => format
    }

    Map.put(context, :export, page!(context, "exportDeck", input))
  end

  step "the deck is written to {string} in {string}, on the MC's machine",
       %{args: [path, project]} = context do
    assert context.export["path"] == path
    assert context.export["host"] == host()
    assert File.regular?(Path.join(World.project(context, project).root, path))
    context
  end

  step "the Studio page lists a {string} export of {string} with {int} slides",
       %{args: [target, entry, slides]} = context do
    project = context.projects |> Map.values() |> hd()
    overview = page!(context, "overview", %{"projectId" => project.id})

    assert %{"entry" => ^entry, "slides" => ^slides, "deck" => "deck." <> _} =
             Enum.find(overview["exports"], &(&1["target"] == target))

    context
  end

  step "the MC's machine has no display", context do
    previous = Map.new(~w(DISPLAY WAYLAND_DISPLAY), &{&1, System.get_env(&1)})

    ExUnit.Callbacks.on_exit(fn ->
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    for name <- Map.keys(previous), do: System.delete_env(name)
    context
  end

  step "the Studio page opens {string} in Studio", %{args: [project]} = context do
    input = %{"projectId" => World.project(context, project).id}
    {reply, context} = World.call(context, "plugins.call", call(@id, "open", input))
    Map.put(context, :reply, reply)
  end

  step "the page is told the MC's machine has no display to open Studio on", context do
    assert {:error, error, _detail} = context.reply
    assert inspect(error) =~ "has no display"

    refute Enum.any?(starts(context.mc.home), &("--mcp" not in &1["argv"])),
           "Studio's window opened"

    context
  end

  # --- helpers ------------------------------------------------------------------------

  # The fake behind an executable `studio`, logging each start to the MC's home.
  defp studio(home) do
    bin = Path.join(home, "studio-bin")
    File.mkdir_p!(bin)
    program = Path.join(bin, "studio")

    File.write!(program, """
    #!/bin/sh
    FAKE_STUDIO_LOG=#{sh(log(home))} exec python3 -I #{sh(@fake)} "$@"
    """)

    File.chmod!(program, 0o755)
    program
  end

  defp log(home), do: Path.join(home, "studio.log")

  # Each start of the fake, `%{"argv", "cwd"}`.
  defp starts(home) do
    case File.read(log(home)) do
      {:ok, text} -> for line <- String.split(text, "\n", trim: true), do: JSON.decode!(line)
      _ -> []
    end
  end

  defp save(context, settings) do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => @id, "settings" => settings})

    context
  end

  defp server!(context, title) do
    connectors = HalC2.Mcp.Connectors.for_thread(World.thread_id(context, title))

    server =
      Enum.find(connectors, &(&1.id == @connector)) ||
        flunk("no Studio server for #{title} in #{inspect(connectors)}")

    assert {:stdio, command, _args} = server.transport
    assert command == context.studio
    server
  end

  defp server_args(%{transport: {:stdio, _command, args}}), do: args

  defp caps(server) do
    args = server_args(server)
    assert ["--mcp", "--caps", caps | _] = args
    caps
  end

  defp pin(context, project, id, doc, line, text, resolved?) do
    dir = Path.join(World.project(context, project).root, ".studio")
    file = Path.join(dir, "review.json")
    File.mkdir_p!(dir)

    comments =
      case File.read(file) do
        {:ok, json} -> JSON.decode!(json)["comments"]
        _ -> []
      end

    comment = %{
      "id" => id,
      "doc" => doc,
      "node" => "n-#{id}",
      "anchor" => %{"path" => doc, "line" => line, "type" => "Text"},
      "source" => "Text {}",
      "orphaned" => false,
      "resolved" => resolved?,
      "thread" => [%{"author" => "Ada", "text" => text, "at" => "2026-12-01T10:00:00Z"}]
    }

    File.write!(file, JSON.encode!(%{"comments" => comments ++ [comment]}))
    context
  end

  defp shown_pin(context, id),
    do: Enum.find(context.overview["pins"], &(&1["id"] == id)) || flunk("no pin #{id}")

  defp first_message(context) do
    World.await_stream(context.handed, fn state ->
      state
      |> HalC2.StreamState.list("message")
      |> Enum.find_value(&(&1["role"] == "user" && &1["text"]))
    end)
  end

  defp page!(context, method, input) do
    {reply, _context} = World.call(context, "plugins.call", call(@id, method, input))

    case reply do
      {:ok, answer} -> answer
      other -> flunk("#{method} answered #{inspect(other)}")
    end
  end

  defp call(id, method, input), do: %{"id" => id, "method" => method, "input" => input}

  defp host do
    {:ok, name} = :inet.gethostname()
    List.to_string(name)
  end

  # The handed thread's first message starts a turn: the fake Codex plays it, so no
  # real agent runs.
  defp fake_codex do
    command = ["python3", "-u", @fake_codex]
    previous = Application.get_env(:hal_c2, :codex_command)

    if previous != command do
      Application.put_env(:hal_c2, :codex_command, command)

      ExUnit.Callbacks.on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :codex_command, previous),
          else: Application.delete_env(:hal_c2, :codex_command)
      end)
    end
  end
end
