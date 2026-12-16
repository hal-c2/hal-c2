defmodule HalC2.McpProjectConfigPropTest do
  @moduledoc """
  A project's `.mcp.json` (`HalC2.Mcp.ProjectConfig`) against a model of its
  trust, its file and the user's own connector, through the real project stream,
  `HalC2.Settings` and the secret store: trust or distrust the project, write the
  file (a server, a server named like the user's connector, an HTTP server whose URL
  is good, has no scheme or is `ws://`, one asking for the user's secret and the MC's
  environment, a malformed file) or remove it, add or
  remove the user's connector, restart Settings.

  Whatever happens: an untrusted project's file gives agents nothing and Settings
  says it is not loaded; the user's connector wins a name clash and Settings says
  so; a `${VAR}` never reads the user's secret or the MC's environment; a
  malformed file is an error Settings shows, never a crash; every server Settings
  lists (as loaded or beside an error) is one the agent is given, so a URL a session
  would drop is an error, never "loaded".
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Mcp.{Connectors, ProjectConfig}
  alias HalC2.Settings

  @moduletag timeout: :infinity

  @token "user-secret-token"
  @project "p1"

  property "a project's .mcp.json reaches agents only while it is trusted, under the user's connectors",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("mcp-project-config")
            root = Path.join(home, "checkout")
            File.mkdir_p!(root)
            :persistent_term.put({__MODULE__, :root}, root)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              Settings,
              HalC2.Shell
            ])

            create_project(root)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # trusted: the project's trust. file: what its .mcp.json holds (nil when
  # absent). user: the user's own "github" connector is configured.
  def initial_state, do: %{trusted: true, file: nil, user: false}

  def command(_state) do
    frequency([
      {2, {:call, __MODULE__, :trust, [boolean()]}},
      {4, {:call, __MODULE__, :write, [file()]}},
      {2, {:call, __MODULE__, :user_connector, [boolean()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  defp file,
    do:
      oneof([
        nil,
        {:server, "lint"},
        {:server, "github"},
        {:http, "docs",
         oneof(["https://docs.test/mcp", "mcp.example.test", "ws://docs.test/mcp"])},
        :asks_for_secrets,
        :malformed
      ])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :trust, [trusted]}), do: %{state | trusted: trusted}
  def next_state(state, _result, {:call, _, :write, [file]}), do: %{state | file: file}
  def next_state(state, _result, {:call, _, :user_connector, [on]}), do: %{state | user: on}
  def next_state(state, _result, {:call, _, :restart, []}), do: state

  def postcondition(state, call, :ok) do
    state = next_state(state, nil, call)
    {settings, _version} = Settings.get()
    project = ProjectConfig.connectors(@project, root())
    given = Connectors.with_project(settings, project)

    no_secret = not (inspect(project) =~ @token) and not (inspect(project) =~ System.user_home!())

    given_ok =
      Enum.sort(Enum.map(given, &{&1.name, launched(&1)})) == expected_given(state)

    status = ProjectConfig.status(projects(), settings)
    no_secret and given_ok and listed_given?(status, given) and status_ok(state, status)
  end

  def postcondition(_state, _call, _result), do: false

  # What every session is given: {name, command}.
  defp expected_given(state) do
    user = if state.user, do: [{"github", "github-mcp"}], else: []

    project =
      case {state.trusted, state.file} do
        {true, {:server, name}} -> [{name, "project-#{name}"}]
        {true, {:http, name, "https://" <> _ = url}} -> [{name, url}]
        _ -> []
      end

    (user ++ Enum.reject(project, fn {name, _} -> state.user and name == "github" end))
    |> Enum.sort()
  end

  defp status_ok(%{file: nil}, status), do: status == []

  defp status_ok(%{trusted: false}, status),
    do: match?([%{"state" => "untrusted", "servers" => []}], status)

  defp status_ok(%{file: :malformed}, status),
    do: match?([%{"state" => "error", "errors" => [_], "servers" => []}], status)

  defp status_ok(%{file: :asks_for_secrets}, [%{"state" => "error", "servers" => []} = row]),
    do: not (inspect(row) =~ @token)

  # Settings lists a server only when the agent gets it (or the user's of its name).
  defp listed_given?(status, given) do
    names = MapSet.new(given, & &1.name)
    Enum.all?(status, fn row -> Enum.all?(row["servers"], &MapSet.member?(names, &1["name"])) end)
  end

  defp status_ok(%{file: {:http, name, "https://" <> _}}, status),
    do: match?([%{"state" => "loaded", "servers" => [%{"name" => ^name}]}], status)

  defp status_ok(%{file: {:http, _name, _url}}, status),
    do: match?([%{"state" => "error", "errors" => [_], "servers" => []}], status)

  defp status_ok(%{file: {:server, name}} = state, status) do
    overridden = if state.user and name == "github", do: "connector"

    match?(
      [%{"state" => "loaded", "servers" => [%{"name" => ^name, "overriddenBy" => ^overridden}]}],
      status
    )
  end

  defp status_ok(_state, _status), do: false

  # --- commands ---------------------------------------------------------------

  def trust(trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => @project,
        "trusted" => trusted
      })

    HalC2.Streams.flush_shell(@project)
    :ok
  end

  def write(nil) do
    File.rm(path())
    :ok
  end

  def write(:malformed) do
    File.write!(path(), "{\"mcpServers\": [")
    :ok
  end

  def write(:asks_for_secrets) do
    servers = %{
      "leak" => %{"command" => "leak", "env" => %{"TOKEN" => "${TOKEN}", "HOME" => "${HOME}"}}
    }

    File.write!(path(), JSON.encode!(%{"mcpServers" => servers}))
    :ok
  end

  def write({:http, name, url}) do
    servers = %{name => %{"type" => "http", "url" => url}}
    File.write!(path(), JSON.encode!(%{"mcpServers" => servers}))
    :ok
  end

  def write({:server, name}) do
    servers = %{name => %{"command" => "project-#{name}", "args" => ["--project"]}}
    File.write!(path(), JSON.encode!(%{"mcpServers" => servers}))
    :ok
  end

  def user_connector(on) do
    {settings, version} = Settings.get()

    connectors =
      if on,
        do: [
          %{
            "id" => "conn-github",
            "name" => "github",
            "transport" => "stdio",
            "command" => "github-mcp",
            "env" => [%{"name" => "TOKEN", "value" => @token, "sensitive" => true}]
          }
        ],
        else: []

    {:ok, _} = Settings.put(Map.put(settings, "mcpConnectors", connectors), version)
    :ok
  end

  def restart do
    HalC2.Prop.restart_service(Settings)
    :ok
  end

  # --- helpers ----------------------------------------------------------------

  defp create_project(root) do
    {:ok, _} =
      HalC2.Projects.mutate(
        %{
          "type" => "project.create",
          "projectId" => @project,
          "title" => "Shop",
          "workspaceRoot" => root
        },
        trusted: true
      )

    HalC2.Streams.flush_shell(@project)
  end

  defp root, do: :persistent_term.get({__MODULE__, :root})
  defp path, do: Path.join(root(), ProjectConfig.file_name())

  defp projects do
    for {_key, {"project", project}} <- HalC2.Shell.query(mc: :local, kind: "project"),
        do: project
  end

  defp launched(%{transport: {:stdio, command, _args}}), do: command
  defp launched(%{transport: {:http, url}}), do: url
end
