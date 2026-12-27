defmodule HalC2.ProjectCommand do
  @moduledoc """
  The project commands of the command line (`mix hal_c2.project`, `hal-c2-service
  project`), after upstream's `t3 project`:

      project add FOLDER [--title TITLE]
      project rename PROJECT TITLE
      project remove PROJECT [--force]
      project list

  PROJECT is a project's id or its folder, in any spelling that expands to it from
  the current directory (`~`, `./`, a trailing slash), even once the folder is gone.
  Folders are expanded here, where the operator is; the rest is `perform/1`. A running
  MC performs it (`POST /api/projects/command` with its access token), so its clients
  see the change at once. With none answering, the command takes the home's lock and
  performs it on the store itself.
  """

  alias HalC2.Projects

  @usage "usage: project add FOLDER [--title TITLE] | rename PROJECT TITLE | " <>
           "remove PROJECT [--force] | list"

  @doc "The release's entry point: prints the outcome, and exits 1 on a failure."
  def main(argv) do
    case run(argv) do
      {:ok, lines} ->
        Enum.each(lines, &IO.puts/1)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc "Runs `argv` as typed in `cwd` by a user whose home is `home`: lines to print, or why not."
  @spec run([String.t()], String.t(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def run(argv, cwd \\ File.cwd!(), home \\ System.user_home!()) do
    with {:ok, argv} <- HalC2.Paths.take_home_flags(argv),
         {:ok, request} <- parse(argv, cwd, home) do
      case HalC2.Web.local_mc() do
        {:ok, base, token} -> through_mc(base, token, request)
        {:error, _} -> in_store(request)
      end
    end
  end

  defp parse([command | args], cwd, home) do
    switches = %{"add" => [title: :string], "remove" => [force: :boolean]}

    case {command, OptionParser.parse(args, strict: Map.get(switches, command, []))} do
      {"add", {opts, [folder], []}} ->
        title(opts[:title], %{"command" => "add", "folder" => expand(folder, cwd, home)})

      {"rename", {[], [project, title], []}} ->
        title(title, named(%{"command" => "rename"}, project, cwd, home))

      {"remove", {opts, [project], []}} ->
        {:ok,
         named(%{"command" => "remove", "force" => opts[:force] == true}, project, cwd, home)}

      {"list", {[], [], []}} ->
        {:ok, %{"command" => "list"}}

      _ ->
        {:error, @usage}
    end
  end

  defp parse([], _cwd, _home), do: {:error, @usage}

  defp title(nil, request), do: {:ok, request}

  defp title(title, request) do
    if String.trim(title) == "",
      do: {:error, "The project title cannot be empty."},
      else: {:ok, Map.put(request, "title", title)}
  end

  defp named(request, project, cwd, home),
    do: Map.merge(request, %{"project" => project, "folder" => expand(project, cwd, home)})

  defp expand(path, cwd, home),
    do: path |> String.replace(~r{^~(?=/|$)}, home) |> Path.expand(cwd)

  @doc """
  Performs a parsed command on this MC's projects: the lines to print, or why not.
  Runs in the MC, or in the command over a stopped MC's store.
  """
  @spec perform(map) :: {:ok, [String.t()]} | {:error, String.t()}
  def perform(%{"command" => "list"}), do: {:ok, Enum.map(Projects.stored(), &line/1)}

  def perform(%{"command" => "add", "folder" => folder} = request) do
    case at(folder) do
      nil ->
        create = %{
          "type" => "project.create",
          "projectId" => HalC2.Environment.uuid4(),
          "workspaceRoot" => folder,
          "title" => request["title"]
        }

        with {:ok, project} <- Projects.mutate(create), do: {:ok, ["Added " <> line(project)]}

      %{"archivedAt" => at, "id" => id} when at != nil ->
        update = %{"type" => "project.update", "projectId" => id, "archived" => false}

        with {:ok, project} <- Projects.mutate(update),
             do: {:ok, ["Unarchived " <> line(project)]}

      _ ->
        {:error, "An active project already exists for #{folder}."}
    end
  end

  def perform(%{"command" => "rename", "title" => title} = request) do
    with {:ok, project} <- find(request) do
      if project["title"] == title do
        {:ok, ["#{request["project"]} is already named #{title}."]}
      else
        update = %{"type" => "project.update", "projectId" => project["id"], "title" => title}
        with {:ok, project} <- Projects.mutate(update), do: {:ok, ["Renamed " <> line(project)]}
      end
    end
  end

  def perform(%{"command" => "remove"} = request) do
    with {:ok, project} <- find(request),
         delete = %{"type" => "project.delete", "projectId" => project["id"]},
         {:ok, _} <- Projects.mutate(Map.put(delete, "force", request["force"])) do
      {:ok, ["Removed " <> line(project)]}
    else
      {:error, "Project " <> _ = message} ->
        {:error, message <> " Pass --force to remove its threads too."}

      error ->
        error
    end
  end

  def perform(_request), do: {:error, @usage}

  defp find(%{"project" => name, "folder" => folder}) do
    projects = Projects.stored()

    case Enum.find(projects, &(&1["id"] == name)) || at(folder, projects) do
      nil -> {:error, "No active project was found for #{name}."}
      project -> {:ok, project}
    end
  end

  defp at(folder, projects \\ Projects.stored()),
    do: Enum.find(projects, &(Path.expand(&1["workspaceRoot"]) == folder))

  defp line(project),
    do: Enum.join([project["id"], project["title"], project["workspaceRoot"]], "\t")

  defp through_mc(base, token, request) do
    http =
      {~c"#{base}/api/projects/command", [{~c"authorization", ~c"Bearer #{token}"}],
       ~c"application/json", JSON.encode!(request)}

    # Upstream waits ten seconds for a busy server's reply.
    case :httpc.request(:post, http, [timeout: 10_000], body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} -> {:ok, JSON.decode!(body)["lines"]}
      {:ok, {{_, status, _}, _, body}} -> {:error, refusal(status, body)}
      {:error, reason} -> {:error, "The MC at #{base} did not reply: #{inspect(reason)}"}
    end
  end

  defp refusal(status, body) do
    case JSON.decode(body) do
      {:ok, %{"message" => message}} -> message
      _ -> "The MC refused the command (HTTP #{status})."
    end
  end

  # No MC answers: one that holds the home's lock is running out of reach, and with
  # none the store is written under the lock, so no MC starts on it meanwhile.
  defp in_store(request) do
    result =
      HalC2.HomeLock.with_lock(fn ->
        {:ok, _} = Application.ensure_all_started(:exqlite)
        services = [{HalC2.Store, path: HalC2.Store.home_path()}, HalC2.Streams]
        {:ok, sup} = Supervisor.start_link(services, strategy: :rest_for_one)

        try do
          perform(request)
        after
          Supervisor.stop(sup)
        end
      end)

    case result do
      {:error, :held} ->
        {:error, "The MC of #{HalC2.Paths.data_dir()} is running but does not answer."}

      result ->
        result
    end
  end
end
