defmodule HalC2Plugins.LjosStudio do
  @moduledoc """
  Ljós Studio in HAL-C2: Studio's design tools for agents, and a Studio page for
  each project.

  Agents get Studio as an MCP server of the plugin's (`mcp_servers/1`): each agent
  session starts its own `studio --mcp` in the thread's checkout, as one client
  per stdio server is how Studio keeps each agent's handles, undo history and
  leases apart. The plugin keeps no process and no state; it only finds the
  `studio` program (its setting, else the PATH). Without one it gives agents
  nothing and the page says how to install it.

  The page asks:

    * `status`: whether `studio` and `ljos` were found, and how to install them.
    * `projects`: the MC's projects (`HalC2.Plugins.Host.workspaces/1`).
    * `overview` (`projectId`): the project's `DESIGN.md` tokens and exports, read
      from its folder (`HalC2Plugins.LjosStudio.Design`), and its documents and
      comment pins, from a short session with Studio (`Client`).
    * `handPins` (`projectId`): starts a thread whose agent works through the open
      pins with Studio's tools.
    * `exportDeck` (`projectId`, `entry`, `format` `pdf` or `pptx`): Studio's deck
      export, written below the project's `build/` on this machine.
    * `open` (`projectId`): opens the project in Studio's window on this machine.
  """
  @behaviour HalC2.Plugins.Extension

  alias HalC2.Plugins.Host
  alias HalC2Plugins.LjosStudio.Client
  alias HalC2Plugins.LjosStudio.Design

  @id "ljos-studio"
  @server "ljos-studio"
  @caps ["inspect,mutate,fs,run", "inspect,mutate", "inspect"]
  @install "Install Ljós Studio on this machine: run mise run install in a Ljós Studio checkout (github.com/hal-c2/ljos-studio), or cargo install --path crates/studio --locked there. Then set its path in the plugin's settings if it is not on the PATH."
  @ljos_install "Previews and decks also need the ljos program: set LJOS, put ljos on the PATH, or set its path in the plugin's settings."
  @overview_ms 30_000
  # A deck renders every screen and state with ljos; plugins.call gives a call ten
  # minutes, and this leaves the answer time to travel.
  @deck_ms 540_000
  @max_pins 200

  # --- agents ------------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def mcp_servers(%{cwd: cwd, settings: settings}) when is_binary(cwd) do
    with program when is_binary(program) <- studio(settings),
         true <- File.dir?(cwd) do
      [
        %{
          "name" => @server,
          "command" => program,
          "args" => ["--mcp", "--caps", caps(settings)] ++ ljos_args(settings) ++ [cwd]
        }
      ]
    else
      _ -> []
    end
  end

  def mcp_servers(_context), do: []

  # --- the page ----------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def call("status", _input, %{settings: settings}), do: {:ok, status(settings)}

  def call("projects", _input, _context), do: Host.workspaces(@id)

  def call("overview", %{"projectId" => id}, %{settings: settings}) when is_binary(id) do
    with {:ok, project} <- project(id) do
      root = project["root"]

      base = %{
        "project" => project,
        "status" => status(settings),
        "tokens" => Design.tokens(root),
        "exports" => Design.exports(root),
        "documents" => [],
        "pins" => [],
        "openPins" => 0,
        "problem" => nil
      }

      {:ok, Map.merge(base, from_studio(settings, root))}
    end
  end

  def call("handPins", %{"projectId" => id}, %{settings: settings}) when is_binary(id) do
    with {:ok, project} <- project(id),
         {:ok, program} <- need_studio(settings),
         {:ok, pins} <- open_pins(program, project["root"]),
         {:ok, launched} <-
           Host.launch_thread(@id, "pins", %{
             "projectId" => id,
             "title" => "Studio pins in #{project["title"]}",
             "workspaceStrategy" => %{"type" => "root"},
             "initialMessage" => %{"text" => hand_off(pins), "attachments" => []}
           }) do
      {:ok, %{"threadId" => launched["threadId"], "pins" => length(pins)}}
    end
  end

  def call("exportDeck", %{"projectId" => id, "entry" => entry} = input, %{settings: settings})
      when is_binary(id) and is_binary(entry) do
    format = input["format"] || "pdf"

    with :ok <- deck_format(format),
         {:ok, project} <- project(id),
         {:ok, program} <- need_studio(settings) do
      args = ["--mcp", "--caps", "inspect,fs,run"] ++ ljos_args(settings) ++ [project["root"]]
      export = %{"entry" => entry, "target" => format}

      case Client.run(program, args, [{"export", export}], @deck_ms) do
        # Studio answers the export's folder, from the project (`out`) and in full
        # (`path`); the deck is `deck.<format>` in it.
        {:ok, [{:ok, %{"out" => folder} = out}]} when is_binary(folder) ->
          {:ok,
           %{
             "path" => Path.join(folder, "deck.#{format}"),
             "slides" => out["slides"],
             "bytes" => out["bytes"],
             "host" => host()
           }}

        {:ok, [{:error, message}]} ->
          {:error, "Studio did not export the deck: #{message}"}

        {:ok, _} ->
          {:error, "Studio answered the export with nothing."}

        {:error, message} ->
          {:error, message}
      end
    end
  end

  def call("open", %{"projectId" => id}, %{settings: settings}) when is_binary(id) do
    with {:ok, project} <- project(id),
         {:ok, program} <- need_studio(settings),
         :ok <- display() do
      launch(program, ljos_args(settings) ++ [project["root"]])
      {:ok, %{"host" => host()}}
    end
  end

  def call(method, _input, _context), do: {:error, "Ljós Studio has no method #{method}."}

  # --- Studio ------------------------------------------------------------------------

  defp status(settings) do
    studio = studio(settings)
    ljos = ljos(settings)

    %{
      "studio" => studio,
      "ljos" => ljos,
      "host" => host(),
      "install" =>
        cond do
          studio == nil -> @install
          ljos == nil -> @ljos_install
          true -> nil
        end
    }
  end

  defp from_studio(settings, root) do
    case studio(settings) do
      nil ->
        %{"problem" => "Ljós Studio is not installed on #{host()}. #{@install}"}

      program ->
        calls = [{"project_open", %{}}, {"review", %{"action" => "list"}}]

        case Client.run(program, ["--mcp", "--caps", "inspect", root], calls, @overview_ms) do
          {:ok, [project, review]} ->
            pins = pins(review)

            %{
              "documents" => documents(project),
              "pins" => Enum.take(pins, @max_pins),
              "openPins" => Enum.count(pins, &(&1["resolved"] != true)),
              "problem" => problem(project, review)
            }

          {:error, message} ->
            %{"problem" => message}
        end
    end
  end

  defp open_pins(program, root) do
    case Client.run(
           program,
           ["--mcp", "--caps", "inspect", root],
           [{"review", %{"action" => "list", "open" => true}}],
           @overview_ms
         ) do
      {:ok, [{:ok, _} = review]} ->
        case pins(review) do
          [] -> {:error, "There are no open pins in this project."}
          pins -> {:ok, pins}
        end

      {:ok, [{:error, message}]} ->
        {:error, "Studio could not list the pins: #{message}"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp documents({:ok, %{"documents" => documents}}) when is_list(documents),
    do: Enum.filter(documents, &is_binary/1)

  defp documents(_answer), do: []

  defp pins({:ok, %{"comments" => comments}}) when is_list(comments),
    do: for(%{} = comment <- comments, do: pin(comment))

  defp pins(_answer), do: []

  defp pin(comment) do
    thread = Enum.filter(List.wrap(comment["thread"]), &is_map/1)
    first = List.first(thread) || %{}
    anchor = if is_map(comment["anchor"]), do: comment["anchor"], else: %{}

    %{
      "id" => comment["id"],
      "doc" => comment["doc"],
      "line" => anchor["line"],
      "type" => anchor["type"],
      "objectId" => anchor["id"],
      "text" => first["text"],
      "author" => first["author"],
      "replies" => max(length(thread) - 1, 0),
      "resolved" => comment["resolved"] == true,
      "orphaned" => comment["orphaned"] == true,
      "at" => (List.last(thread) || %{})["at"]
    }
  end

  defp problem(project, review) do
    Enum.find_value([project, review], fn
      {:error, message} -> "Studio could not read the project: #{message}"
      _ -> nil
    end)
  end

  defp hand_off(pins) do
    list =
      Enum.map_join(pins, "\n", fn pin ->
        where =
          Enum.reject([pin["doc"], pin["line"] && "line #{pin["line"]}", pin["type"]], &is_nil/1)

        "- #{pin["id"]} (#{Enum.join(where, ", ")}): #{pin["text"]}"
      end)

    """
    Work through the open Ljós Studio comment pins in this project with the #{@server} MCP server's tools.

    For each pin: read it with `review` (`action: "list"`, `open: true`), change its object and no other (find it by the comment's `node`, or its `source` for the text), then resolve it with `review` (`action: "resolve"`, `comment`: its id) with `text` saying what you did. Leave a pin you cannot settle open, with a `reply` saying why.

    The open pins:
    #{list}
    """
  end

  defp need_studio(settings) do
    case studio(settings) do
      nil -> {:error, "Ljós Studio is not installed on #{host()}. #{@install}"}
      program -> {:ok, program}
    end
  end

  # The program the setting names, else `studio` on the PATH.
  defp studio(settings), do: program(settings["studioProgram"], "studio")

  defp ljos(settings) do
    program(settings["ljosProgram"], nil) || program(System.get_env("LJOS"), "ljos")
  end

  defp program(path, fallback) do
    path = if is_binary(path), do: String.trim(path), else: ""

    cond do
      path != "" and Path.type(path) == :absolute ->
        if File.regular?(path), do: path

      path != "" ->
        System.find_executable(path)

      is_binary(fallback) ->
        System.find_executable(fallback)

      true ->
        nil
    end
  end

  defp ljos_args(settings) do
    case program(settings["ljosProgram"], nil) do
      nil -> []
      path -> ["--ljos", path]
    end
  end

  defp caps(settings) do
    if settings["agentAccess"] in @caps, do: settings["agentAccess"], else: hd(@caps)
  end

  defp deck_format(format) when format in ["pdf", "pptx"], do: :ok
  defp deck_format(format), do: {:error, "A deck is pdf or pptx, not #{inspect(format)}."}

  defp project(id) do
    with {:ok, projects} <- Host.workspaces(@id) do
      case Enum.find(projects, &(&1["id"] == id)) do
        nil -> {:error, "There is no project #{id} on #{host()}."}
        project -> {:ok, project}
      end
    end
  end

  defp host do
    case :inet.gethostname() do
      {:ok, name} -> List.to_string(name)
      _ -> "this machine"
    end
  end

  # A window needs a display on the MC's machine: macOS and Windows have one; on
  # Linux and the BSDs it is the session's Wayland or X display.
  defp display do
    case :os.type() do
      {:unix, :darwin} ->
        :ok

      {:win32, _} ->
        :ok

      _ ->
        if System.get_env("WAYLAND_DISPLAY") || System.get_env("DISPLAY"),
          do: :ok,
          else: {:error, "#{host()} has no display to open Studio's window on."}
    end
  end

  # The window is started detached, in a session of its own and with its standard
  # streams on /dev/null, so it outlives the call and shares no pipe with the MC.
  defp launch(program, args) do
    case :os.type() do
      {:win32, _} ->
        port = Port.open({:spawn_executable, program}, [:nouse_stdio, :hide, args: args])
        Port.close(port)

      _ ->
        session = if setsid = System.find_executable("setsid"), do: [setsid], else: []
        script = ~s("$@" </dev/null >/dev/null 2>&1 &)
        System.cmd("/bin/sh", ["-c", script, "sh" | session ++ [program | args]])
    end

    :ok
  end
end
