defmodule HalC2.Claude.AgentFiles do
  @moduledoc """
  The model a subagent of Claude's runs on, which its launch call names only sometimes:
  otherwise its agent file does, a Markdown file with a header in the `agents` folder
  of a `.claude` folder.

  Of files with the same `name`, the project's win over the user's, and the ones closest
  to the session's folder over those further up its repository, as Claude Code ranks
  them. An agent of a plugin or of the organisation's is not looked up.
  """

  alias HalC2.Claude.{Provider, Skills}

  # Agent folders hold a handful of files. These bound what a checkout can have read.
  @max_entries 1_000
  @max_depth 6
  @max_bytes 65_536
  @max_name 256

  @doc """
  The model the launch call `input` of instance `instance` starts its subagent on, for a
  session at `cwd` (nil when the project's agent files are not Claude's to read either).
  Nil when nothing names one: the subagent runs on its owner's.
  """
  @spec model(String.t(), String.t() | nil, map) :: String.t() | nil
  def model(instance, cwd, input) do
    everywhere = named(Provider.env_value(instance, "CLAUDE_CODE_SUBAGENT_MODEL"))
    forced? = Provider.env_value(instance, "CLAUDE_CODE_SUBAGENT_MODEL_FORCE") == "1"

    model =
      if(forced?, do: everywhere) || named(input["model"]) ||
        from_file(input["subagent_type"], Provider.config_dir(instance, cwd), cwd) || everywhere

    if model != "inherit", do: model
  end

  defp from_file(name, config_dir, cwd) when is_binary(name) and name != "" do
    # The user may keep their own agents behind links. A project's are read only where
    # they stand, so none reaches outside it.
    folders =
      Enum.map(project_folders(cwd), &{&1, fn path -> File.lstat(path) end}) ++
        [{Path.join(config_dir, "agents"), fn path -> File.stat(path) end}]

    Enum.find_value(folders, fn {folder, stat} ->
      folder
      |> entries(stat, @max_depth)
      |> Stream.take(@max_entries)
      |> Enum.find_value(&declared(&1, name))
    end)
    |> then(&if is_map(&1), do: named(&1["model"]))
  end

  defp from_file(_name, _config_dir, _cwd), do: nil

  # The agent folders from `cwd` up to the root of its repository, closest first.
  defp project_folders(nil), do: []

  defp project_folders(cwd) do
    cwd = Path.expand(cwd)
    root = Skills.repository_root(cwd) || cwd

    cwd
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.reduce_while([], fn dir, dirs ->
      {if(dir in [root, "/"], do: :halt, else: :cont), [dir | dirs]}
    end)
    |> Enum.reverse()
    |> Enum.filter(&directory?(Path.join(&1, ".claude")))
    |> Enum.map(&Path.join([&1, ".claude", "agents"]))
    |> Enum.filter(&directory?/1)
  end

  defp directory?(path), do: match?({:ok, %{type: :directory}}, File.lstat(path))

  # What is in `folder` and the folders under it: the path of an agent file, nil for
  # anything else, so that what is passed over counts too.
  defp entries(_folder, _stat, 0), do: []

  defp entries(folder, stat, depth) do
    case File.ls(folder) do
      {:ok, names} ->
        names |> Enum.sort() |> Stream.flat_map(&entry(Path.join(folder, &1), stat, depth))

      _ ->
        []
    end
  end

  defp entry(path, stat, depth) do
    case stat.(path) do
      {:ok, %{type: :directory}} -> Stream.concat([nil], entries(path, stat, depth - 1))
      {:ok, %{type: :regular}} -> [if(Path.extname(path) == ".md", do: path)]
      _ -> [nil]
    end
  end

  # The header of the agent file at `path` when it is the agent `name`'s.
  defp declared(nil, _name), do: nil

  defp declared(path, name) do
    with {:ok, text} <- head(path),
         {:ok, %{"name" => ^name} = header} <- Skills.frontmatter(text),
         do: header,
         else: (_ -> nil)
  end

  # Only files `entries/3` found in an agent folder are read, up to a bound.
  # sobelow_skip ["Traversal.FileModule"]
  defp head(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes)) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      _ -> :error
    end
  end

  # A file can put anything where the name goes: only what may be one is kept.
  defp named(model) when is_binary(model) and byte_size(model) <= @max_name do
    if String.valid?(model) and String.trim(model) != "", do: String.trim(model)
  end

  defp named(_model), do: nil
end
