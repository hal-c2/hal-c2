defmodule HalC2.WorkspaceExactFilesPropTest do
  @moduledoc """
  `HalC2.Workspace` against a model of a project folder whose names differ by a space,
  a dot or how an accent is composed, and whose contents start with a byte-order mark,
  are not UTF-8, are empty or are over the read limit.

  What is read is what is on disk, however few bytes the filesystem hands over at a
  time, or it is refused. A save changes exactly the file it names, which keeps its
  byte-order mark, and a folder's listing is that folder's.

  A backslash is part of a folder's name, as on Linux and macOS. One called `..\\d` is
  listed too, while its files are neither read nor saved: what reads such a path next may
  take it for a way out.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @bom "\uFEFF"
  @limit 1_048_576
  @way_out "..\\d"
  @folders ["", "d", " d", "d ", " ", "d\\e", @way_out]
  # The last two are one letter to a reader and two names on disk.
  @names ["a", " a", "a ", " a ", "  ", "a.", ".a", "...", ".a ", "\u00E9", "e\u0301"]
  @texts [:empty, :text, :bom, :bom_only, :two_boms, :late_bom]
  @kinds @texts ++ [:latin1, :nul, :utf16, :bom_latin1, :big]

  property "files are read as they are and saved under their exact name",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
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

  defp start_case do
    dir = HalC2.Prop.scratch_home("workspace-exact")
    home = Path.join(dir, "mc")
    root = Path.join(dir, "project")
    File.mkdir_p!(home)
    for folder <- @folders, do: File.mkdir_p!(Path.join(root, folder))
    HalC2.Prop.put_env(:home, home)
    HalC2.Prop.put_env(:file_read, &:file.read/2)
    Process.put(:root, root)
    HalC2.Prop.start_services([HalC2.Workspace])
  end

  # --- model ------------------------------------------------------------------

  # {folder, name} => the bytes on disk; absent is missing.
  def initial_state, do: %{}

  def command(_state) do
    file = {oneof(@folders), oneof(@names)}

    frequency([
      {3, {:call, __MODULE__, :put, [file, oneof(@kinds)]}},
      {1, {:call, __MODULE__, :remove, [file]}},
      {4, {:call, __MODULE__, :save, [file, oneof(@texts)]}},
      {4, {:call, __MODULE__, :read, [file, oneof([1, 3, 65_536])]}},
      {2, {:call, __MODULE__, :list, [oneof(@folders)]}}
    ])
  end

  # A big file a byte at a time only takes long.
  def precondition(state, {:call, _, :read, [file, piece]}),
    do: piece > 3 or byte_size(Map.get(state, file, "")) < @limit

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :put, [file, kind]}),
    do: Map.put(state, file, contents(kind))

  def next_state(state, _result, {:call, _, :remove, [file]}), do: Map.delete(state, file)

  def next_state(state, _result, {:call, _, :save, [{@way_out, _}, _]}), do: state

  def next_state(state, _result, {:call, _, :save, [file, kind]}) do
    text = contents(kind)
    mark? = bom?(Map.get(state, file, "")) and not bom?(text)
    Map.put(state, file, if(mark?, do: @bom <> text, else: text))
  end

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :save, [{@way_out, _}, _]}, {result, disk}),
    do: match?({:error, %{"failure" => "workspace_path_outside_root"}}, result) and disk == state

  def postcondition(_state, {:call, _, :read, [{@way_out, _}, _]}, result),
    do: match?({:error, %{"failure" => "workspace_path_outside_root"}}, result)

  def postcondition(state, {:call, _, :save, [file, _]} = call, {result, disk}),
    do: result == {:ok, %{"relativePath" => path(file)}} and disk == next_state(state, nil, call)

  def postcondition(state, {:call, _, :read, [file, _piece]}, result) do
    on_disk = Map.get(state, file)

    case result do
      {:ok, %{"contents" => read, "truncated" => cut?} = answer} ->
        on_disk != nil and answer["relativePath"] == path(file) and
          answer["byteLength"] == byte_size(on_disk) and cut? == byte_size(on_disk) > @limit and
          read == binary_part(on_disk, 0, min(byte_size(on_disk), @limit))

      {:error, %{"failure" => "binary_file"}} ->
        String.contains?(on_disk, <<0>>)

      {:error, %{"failure" => "not_utf8"}} ->
        not String.valid?(on_disk) and not String.contains?(on_disk, <<0>>)

      {:error, _} ->
        on_disk == nil
    end
  end

  def postcondition(state, {:call, _, :list, [folder]}, result) do
    files = for {{^folder, _} = file, _} <- state, do: {path(file), "file"}
    folders = if folder == "", do: for(f <- @folders, f != "", do: {f, "directory"}), else: []

    match?({:ok, _}, result) and
      Enum.sort(for(e <- elem(result, 1)["entries"], do: {e["path"], e["kind"]})) ==
        Enum.sort(files ++ folders)
  end

  def postcondition(_state, _call, _result), do: true

  defp bom?(bytes), do: String.starts_with?(bytes, @bom)

  defp contents(:empty), do: ""
  defp contents(:text), do: "one\n"
  defp contents(:bom), do: @bom <> "one\n"
  defp contents(:bom_only), do: @bom
  defp contents(:two_boms), do: @bom <> @bom <> "one\n"
  defp contents(:late_bom), do: "one" <> @bom
  defp contents(:latin1), do: <<"caf", 0xE9>>
  defp contents(:nul), do: <<"a", 0, "b">>
  defp contents(:utf16), do: <<0xFF, 0xFE, "a", 0>>
  defp contents(:bom_latin1), do: <<@bom, "caf", 0xE9>>
  defp contents(:big), do: String.duplicate("x", @limit + 1)

  # --- commands ---------------------------------------------------------------

  def put(file, kind), do: File.write!(on_disk(file), contents(kind))
  def remove(file), do: File.rm_rf!(on_disk(file))

  def save(file, kind) do
    result = HalC2.Workspace.write_file(Map.put(input(file), "contents", contents(kind)))
    {result, disk()}
  end

  def read(file, piece) do
    Application.put_env(:hal_c2, :file_read, &:file.read(&1, min(&2, piece)))
    result = HalC2.Workspace.read_file(input(file))
    Application.put_env(:hal_c2, :file_read, &:file.read/2)
    result
  end

  def list(folder),
    do: HalC2.Workspace.list_entries(%{"cwd" => Process.get(:root), "directoryPath" => folder})

  # Every file in the project, wherever it is, so one saved under another name shows.
  defp disk do
    root = Process.get(:root)

    for folder <- @folders,
        name <- File.ls!(Path.join(root, folder)),
        path = Path.join([root, folder, name]),
        File.regular?(path),
        into: %{},
        do: {{folder, name}, File.read!(path)}
  end

  defp input(file), do: %{"cwd" => Process.get(:root), "relativePath" => path(file)}
  defp on_disk(file), do: Path.join(Process.get(:root), path(file))
  defp path({"", name}), do: name
  defp path({folder, name}), do: folder <> "/" <> name
end
