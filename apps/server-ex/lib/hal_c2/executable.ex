defmodule HalC2.Executable do
  @moduledoc """
  Finds a command on the executable search path, for everything the MC launches.

  A directory on that path can be a network mount that stopped answering, and a look at
  a file in it then waits for as long as the mount is gone. `System.find_executable/1`
  looks through Erlang's file server, the one process behind every `File` call of the MC,
  so a single launch would hold all of them. The looks are made here instead, one at a
  time: a launch behind such a directory waits, with the other launches that would wait on
  it too, and holds one of the VM's I/O threads however many there are.
  """
  use GenServer

  import Bitwise

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The full path of `name` on `path` (the MC's own search path unless given), as
  `System.find_executable/1` finds it, or nil. A caller waits as long as the directories do.
  """
  @spec find(String.t(), String.t()) :: String.t() | nil
  def find(name, path \\ System.get_env("PATH", "")) do
    case {:os.type(), GenServer.whereis(__MODULE__)} do
      # Windows tries each program extension; its lookup is Erlang's own.
      {{:win32, _}, _} -> windows(name, path)
      # A command line run without the MC's processes, or before they start.
      {_, nil} -> search(name, path)
      {_, server} -> GenServer.call(server, {:find, name, path}, :infinity)
    end
  end

  @doc """
  `System.cmd/3` for a command named without its folder, which it would look up through
  the file server. Raises `:enoent` as it does when there is no such command.
  """
  # The callers name the command themselves; it is looked up on the MC's own search path.
  # sobelow_skip ["CI.System"]
  @spec cmd(String.t(), [String.t()], keyword) :: {Collectable.t(), non_neg_integer}
  def cmd(name, args, opts \\ []),
    do: System.cmd(find(name) || :erlang.error(:enoent), args, opts)

  @doc """
  `File.stat/1` of a file in a folder of the search path, for a caller with rules of its
  own for what it takes from there. It waits its turn with the lookups.
  """
  @spec stat(String.t()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  def stat(file) do
    case GenServer.whereis(__MODULE__) do
      nil -> look(file)
      server -> GenServer.call(server, {:stat, file}, :infinity)
    end
  end

  @doc "Whether `file`, in a folder of the search path, is a regular file (`stat/1`)."
  @spec regular?(String.t()) :: boolean
  def regular?(file), do: match?({:ok, %{type: :regular}}, stat(file))

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:find, name, path}, _from, state),
    do: {:reply, search(name, path), state}

  def handle_call({:stat, file}, _from, state), do: {:reply, look(file), state}

  defp windows(name, path) do
    case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      false -> nil
      found -> List.to_string(found)
    end
  end

  defp search(name, path) do
    if Path.type(name) == :absolute,
      do: if(executable?(name), do: name),
      else:
        path
        |> String.split(":")
        |> Enum.map(&Path.join(directory(&1), name))
        |> Enum.find(&executable?/1)
  end

  # An empty entry is the folder the MC runs in, as a shell reads it.
  defp directory(""), do: "."
  defp directory(entry), do: entry

  defp executable?(file) do
    case look(file) do
      {:ok, %{type: :regular, mode: mode}} -> (mode &&& 0o111) != 0
      _ -> false
    end
  end

  # Raw, so it is made in this process and not in the file server.
  defp look(file) do
    hook(file)

    with {:ok, info} <- :file.read_file_info(file, [:raw]),
         do: {:ok, File.Stat.from_record(info)}
  end

  # Tests hold a look at a file here, as a mount that stopped answering does: `{module,
  # function, args}`, called with the file.
  defp hook(file) do
    case Application.get_env(:hal_c2, :executable_hook) do
      {m, f, a} -> apply(m, f, a ++ [file])
      nil -> :ok
    end
  end
end
