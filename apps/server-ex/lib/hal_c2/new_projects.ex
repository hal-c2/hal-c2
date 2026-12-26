defmodule HalC2.NewProjects do
  @moduledoc """
  Projects started from just a name (`projects.createNew`, upstream #14527): a folder of
  the MC's own `projects` directory, named after the project, holding a git repository
  with a README, an icon and a first commit.

  Making the folder is what claims it, so two projects of one name made at once get a
  folder each. A creation that fails takes back what it made and nothing else.
  """

  alias HalC2.{Git, Paths, Projects}
  alias HalC2.Orchestration.UserFacingErrors

  @max_name 200
  @max_error 1000
  @attempts 100
  @git_timeout 10_000
  # The first commit runs the user's hooks and signing.
  @commit_timeout 30_000

  # Dark enough for white initials.
  @backgrounds ~w(#dc2626 #ea580c #d97706 #16a34a #059669 #0d9488 #0891b2 #0284c7 #2563eb
                  #4f46e5 #7c3aed #9333ea #c026d3 #db2777 #e11d48)

  @no_git "Git isn't installed on this machine. Install Git to create a project."

  @doc """
  `projects.createNew`: `{:ok, %{"projectId", "workspaceRoot"}}`, with why the first commit
  failed as `"commitError"`: the project and its files are there either way.
  """
  @spec create(map) :: {:ok, map} | {:error, String.t() | map}
  def create(input) do
    with {:ok, name} <- name(input["name"]),
         :ok <- git_installed(),
         {:ok, folder} <- claim(name) do
      files = starter_files(name)

      with :ok <- fill(folder, files),
           commit_error = first_commit(folder),
           {:ok, project} <- project(folder, name) do
        created = %{"projectId" => project["id"], "workspaceRoot" => folder}
        {:ok, if(commit_error, do: Map.put(created, "commitError", commit_error), else: created)}
      else
        {:error, _} = error ->
          take_back(folder, files)
          error
      end
    end
  end

  @doc "The folder that holds the projects started from a name."
  def root, do: Path.join(Paths.data_dir(), "projects")

  @doc ~S(The folder name of a project called `name`: "Pinball Stats" is "pinball-stats".)
  @spec folder_name(String.t()) :: String.t()
  def folder_name(name) do
    slug =
      name
      |> String.normalize(:nfkd)
      |> String.replace(~r/[\x{0300}-\x{036F}]/u, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim_leading("-")
      |> String.slice(0, 64)
      |> String.trim_trailing("-")

    cond do
      slug == "" -> "project"
      # Windows makes no file or folder of these names.
      slug =~ ~r/^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/ -> slug <> "-project"
      true -> slug
    end
  end

  defp name(name) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" ->
        {:error, "Enter a project name."}

      String.length(name) > @max_name ->
        {:error, "A project name has at most #{@max_name} characters."}

      true ->
        {:ok, name}
    end
  end

  defp name(_name), do: {:error, "Enter a project name."}

  defp git_installed do
    git = Application.get_env(:hal_c2, :git_command, "git")
    if System.find_executable(git), do: :ok, else: {:error, @no_git}
  end

  # A folder a project is registered at is taken, though the user has since deleted it.
  # sobelow_skip ["Traversal.FileModule"]
  defp claim(name) do
    slug = folder_name(name)
    taken = MapSet.new(Projects.stored_roots())
    Paths.mkdir_private!(root())

    1..@attempts
    |> Stream.map(&Path.join(root(), if(&1 == 1, do: slug, else: "#{slug}-#{&1}")))
    |> Stream.reject(&(&1 in taken))
    |> Enum.find_value(fn folder ->
      case File.mkdir(folder) do
        :ok -> {:ok, folder}
        {:error, :eexist} -> nil
        {:error, reason} -> {:error, not_made(:file.format_error(reason))}
      end
    end) || {:error, not_made("every folder name for \"#{slug}\" is taken")}
  rescue
    error in File.Error -> {:error, not_made(:file.format_error(error.reason))}
  end

  defp not_made(why), do: "Failed to create the project folder: #{why}"

  # Named and forced, so an ignore rule of the user's (`*.svg`) drops neither file. The
  # files end their lines in LF, which a git with `core.safecrlf` refuses to stage where it
  # would convert them: it is off for this one command (upstream #29843).
  # sobelow_skip ["Traversal.FileModule"]
  defp fill(folder, files) do
    paths = Enum.map(files, &elem(&1, 0))

    with :ok <- git(folder, ["init", "--initial-branch=#{first_branch(folder)}"]),
         :ok <- File.mkdir(Path.join(folder, "assets")),
         :ok <- write(folder, files),
         :ok <- git(folder, ~w(-c core.safecrlf=false add --force --) ++ paths) do
      :ok
    else
      {:error, reason} when is_atom(reason) -> {:error, not_made(:file.format_error(reason))}
      {:error, message} -> {:error, not_made(message)}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write(folder, files) do
    Enum.reduce_while(files, :ok, fn {path, content}, :ok ->
      case File.write(Path.join(folder, path), content, [:exclusive]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp first_branch(folder) do
    case Git.ok(folder, ~w(config --get init.defaultBranch), timeout: @git_timeout) do
      {:ok, out} -> if(String.trim(out) == "", do: "main", else: String.trim(out))
      _ -> "main"
    end
  end

  defp git(folder, args) do
    case Git.run(folder, args, timeout: @git_timeout) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{err: err}} -> {:error, last_line(err) || "git failed"}
      {:error, message} -> {:error, message}
    end
  end

  # Why the first commit failed, or nil. Nobody is there to answer a prompt, so one for a
  # signing key fails it.
  defp first_commit(folder) do
    opts = [
      timeout: Application.get_env(:hal_c2, :first_commit_timeout, @commit_timeout),
      unattended: true,
      stop_children: {__MODULE__, make_ref()}
    ]

    case Git.run(folder, ["commit", "--message", "Initial commit"], opts) do
      {:ok, %{status: 0}} -> nil
      {:ok, %{err: err}} -> commit_failure(err)
      {:error, message} -> message
    end
  end

  # git's own words on a missing identity run over several lines.
  defp commit_failure(err) do
    if err =~ ~r/identity unknown|tell me who you are|no (name|email) was given/i,
      do: "Git has no name or email on this machine. Set user.name and user.email, then commit.",
      else: last_line(err) || "Git could not make the first commit."
  end

  defp last_line(text) do
    line =
      text
      |> String.replace_invalid()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> List.last()

    line && line |> UserFacingErrors.sanitize_failure() |> String.slice(0, @max_error)
  end

  # The folder is inside the MC's own, where clients get at registered projects alone, which
  # are read from the shell: it has this one before the client is told of it.
  defp project(folder, name) do
    id = HalC2.Environment.uuid4()

    with {:ok, project} <-
           Projects.mutate_for_client(%{
             "type" => "project.create",
             "projectId" => id,
             "title" => name,
             "workspaceRoot" => folder
           }) do
      HalC2.Streams.flush_shell(id)
      {:ok, project}
    end
  end

  # The repository and the starter files as they were written; a folder that holds
  # anything else by now stays with it.
  # sobelow_skip ["Traversal.FileModule"]
  defp take_back(folder, files) do
    Paths.remove_tree(Path.join(folder, ".git"))

    for {path, content} <- files,
        file = Path.join(folder, path),
        File.read(file) == {:ok, content},
        do: File.rm(file)

    File.rmdir(Path.join(folder, "assets"))
    File.rmdir(folder)
  end

  defp starter_files(name),
    do: [{"README.md", readme(name)}, {"assets/icon.svg", icon(name)}]

  defp readme(name) do
    """
    <img src="assets/icon.svg" width="64" height="64" alt="">

    # #{name}

    Created in [HAL-C2](https://github.com/hal-c2/hal-c2).
    """
  end

  # The name's initials on a colour the name picks.
  defp icon(name) do
    initials =
      case String.split(name, ~r/[^\p{L}\p{N}]+/u, trim: true) do
        [] -> String.first(name)
        words -> words |> Enum.take(2) |> Enum.map_join(&String.first/1) |> String.upcase()
      end

    size = if String.length(initials) > 1, do: 26, else: 32

    """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
      <rect width="64" height="64" rx="14" fill="#{background(name)}"/>
      <text x="32" y="32" dy="0.35em" text-anchor="middle" font-family="ui-sans-serif, system-ui, -apple-system, sans-serif" font-size="#{size}" font-weight="600" fill="#ffffff">#{Plug.HTML.html_escape(initials)}</text>
    </svg>
    """
  end

  defp background(name),
    do: Enum.at(@backgrounds, rem(:erlang.crc32(name), length(@backgrounds)))
end
