defmodule HalC2.WorkspaceSavePropTest do
  @moduledoc """
  Saves through `HalC2.Workspace` that succeed, run out of room, or are cut off by a kill
  at any thing they do (the `.gitignore`, the text or the rename; in place, either write),
  while other files are saved, a second save of the same file waits, agents write files
  themselves, and `HalC2.FileSave.sweep/0` runs.

  A file holds its old text whole until a save of it has succeeded, and then the new one;
  its mode and its other names stay. Beside the files is only what a running or a killed
  save has there, the sweep takes the killed ones' alone, and `git add -A` finds none of it
  at any step. The one exception is the one the module names: a save killed while it writes
  in place can leave part of each text.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{FileSave, Workspace}

  @moduletag timeout: :infinity

  # `linked` has another name, `other`, and the folder of the last cannot be written in:
  # these two are saved in place.
  @beside ["a", "b"]
  @in_place ["linked", "shut/c"]
  @files @beside ++ @in_place
  @texts [:one, :two, :three, :long]
  @outcomes [:ok, :kill_renamed] ++ for(how <- [:fail, :kill], step <- 1..3, do: {how, step})
  # The user's own, whatever they are called.
  @users [".hal-c2-save.0123456789abcdef", ".hal-c2-save.fedcba9876543210/text"]

  property "a file is its old text or its new one, however a save of it ends",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            for {pid, _ref} <- savers(), do: Process.exit(pid, :kill)
            File.chmod!(at("shut"), 0o755)
            # One killed at its `.gitignore` cannot be listed, and so not removed.
            for left <- Path.wildcard(at(".hal-c2-save.*"), match_dot: true),
                do: File.chmod!(left, 0o700)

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
    dir = HalC2.Prop.scratch_home("workspace-save")
    home = Path.join(dir, "mc")
    Process.put(:root, Path.join(dir, "project"))
    for folder <- [home, at("shut")], do: File.mkdir_p!(folder)
    {_, 0} = git(["init", "-q"])

    for file <- @users do
      File.mkdir_p!(Path.dirname(at(file)))
      File.write!(at(file), "mine\n")
    end

    for file <- @in_place, do: put(file, :one, 0o755)
    File.ln!(at("linked"), at("other"))
    File.chmod!(at("shut"), 0o555)

    test = self()
    HalC2.Prop.put_env(:home, home)
    HalC2.Prop.put_env(:file_save_notes, true)
    HalC2.Prop.put_env(:file_write, &write(test, &1, &2))
    HalC2.Prop.put_env(:file_rename, &rename/2)
    HalC2.Prop.start_services([Workspace])
  end

  # --- model ------------------------------------------------------------------

  # files: name => {text, mode}, `:torn` after a kill in place; absent is missing.
  # saves: name => the texts being saved, the first one running and the next waiting.
  # left: how many killed saves have something beside their file.
  def initial_state,
    do: %{files: Map.new(@in_place, &{&1, {contents(:one), 0o755}}), saves: %{}, left: 0}

  def command(state) do
    running = Map.keys(state.saves)

    frequency(
      [
        {3, {:call, __MODULE__, :put, [oneof(@files), oneof(@texts), oneof([0o600, 0o755])]}},
        {1, {:call, __MODULE__, :remove, [oneof(@beside)]}},
        {6, {:call, __MODULE__, :save, [oneof(@files), oneof(@texts)]}},
        {2, {:call, __MODULE__, :sweep, []}}
      ] ++
        if(running == [],
          do: [],
          else: [{8, {:call, __MODULE__, :finish, [oneof(running), oneof(@outcomes)]}}]
        )
    )
  end

  def precondition(state, {:call, _, name, [file | _]}) when name in [:put, :remove],
    do: not is_map_key(state.saves, file)

  # What a save after a torn one does depends on how much of the torn one there is.
  def precondition(state, {:call, _, :save, [file, _]}),
    do: length(Map.get(state.saves, file, [])) < 2 and state.files[file] != :torn

  def precondition(state, {:call, _, :finish, [file, outcome]}) do
    case Map.get(state.saves, file, []) do
      [] -> false
      [_] -> true
      [_, _] -> file in @beside or not match?({:kill, _}, outcome)
    end
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :put, [file, text, mode]}),
    do: put_in(state.files[file], {contents(text), mode})

  def next_state(state, _result, {:call, _, :remove, [file]}),
    do: %{state | files: Map.delete(state.files, file)}

  def next_state(state, _result, {:call, _, :save, [file, text]}),
    do: %{state | saves: Map.update(state.saves, file, [text], &(&1 ++ [text]))}

  def next_state(state, _result, {:call, _, :sweep, []}), do: %{state | left: 0}

  def next_state(state, _result, {:call, _, :finish, [file, outcome]}) do
    {[text | waiting], saves} = Map.pop!(state.saves, file)
    saves = if waiting == [], do: saves, else: Map.put(saves, file, waiting)
    old = state.files[file]
    {_ended, now, left} = ended(file in @in_place, old, text, outcome)
    files = if now, do: Map.put(state.files, file, now), else: state.files
    %{state | saves: saves, files: files, left: state.left + left}
  end

  # How a save ends, what the file is then, and what is left beside it.
  defp ended(in_place?, old, text, outcome) do
    text = contents(text)
    new = {text, if(old, do: elem(old, 1), else: :new)}

    case outcome do
      :ok -> {:saved, new, 0}
      :kill_renamed when in_place? -> {:saved, new, 0}
      # The folder the text was in.
      :kill_renamed -> {:killed, new, 1}
      # In place, only a longer text takes a second write, and nothing a third.
      {_, 3} when in_place? -> {:saved, new, 0}
      {_, 2} when in_place? and byte_size(text) <= byte_size(elem(old, 0)) -> {:saved, new, 0}
      {:fail, _} -> {:failed, old, 0}
      {:kill, _} when in_place? -> {:killed, :torn, 0}
      {:kill, _} -> {:killed, old, 1}
    end
  end

  def postcondition(state, {:call, _, name, args} = call, {answer, seen}) do
    next = next_state(state, nil, call)
    torn = for {file, :torn} <- next.files, do: file

    beside = next.left + Enum.count(next.saves, fn {file, _} -> file in @beside end)

    answered?(state, name, args, answer) and seen.users == ["mine\n", "mine\n"] and
      seen.beside == beside and Map.drop(seen.files, torn) == Map.drop(next.files, torn) and
      seen.other == seen.files["linked"] and
      seen.git == Enum.sort(["other" | @users] ++ Map.keys(next.files))
  end

  defp answered?(state, :finish, [file, outcome], answer) do
    {ended, _now, _left} =
      ended(file in @in_place, state.files[file], hd(state.saves[file]), outcome)

    ended == answer
  end

  defp answered?(_state, _name, _args, answer), do: answer == :ok

  defp contents(:one), do: "1\n"
  defp contents(:two), do: "2\n"
  defp contents(:three), do: "three\n"
  defp contents(:long), do: String.duplicate("long\n", 500)

  # --- commands ---------------------------------------------------------------

  def put(file, text, mode) do
    File.write!(at(file), contents(text))
    File.chmod!(at(file), mode)
    {:ok, look()}
  end

  def remove(file), do: {File.rm_rf!(at(file)) && :ok, look()}

  # Returns once the save is about to write, or waits for the one before it.
  def save(file, text) do
    input = %{"cwd" => Process.get(:root), "relativePath" => file, "contents" => contents(text)}
    saver = spawn_monitor(fn -> exit({:answer, Workspace.write_file(input)}) end)
    waiting = Process.get({:saves, file}, [])
    Process.put({:saves, file}, waiting ++ [saver])
    if waiting == [], do: await_write(saver)
    {:ok, look()}
  end

  def finish(file, outcome) do
    [{pid, ref} | waiting] = Process.get({:saves, file})
    alone? = not Enum.any?(waiting, &writing?/1)
    send(pid, {:go, outcome})

    answer =
      receive do
        {:DOWN, ^ref, _, _, {:answer, {:ok, _}}} -> :saved
        {:DOWN, ^ref, _, _, {:answer, {:error, %{"message" => said}}}} -> failed(said)
        {:DOWN, ^ref, _, _, :killed} -> :killed
        {:DOWN, ^ref, _, _, reason} -> reason
      after
        30_000 -> :hangs
      end

    Process.put({:saves, file}, waiting)
    if waiting != [], do: await_write(hd(waiting))
    {if(alone?, do: answer, else: :two_write_at_once), look()}
  end

  def sweep, do: {FileSave.sweep(), look()}

  defp failed(said), do: if(said =~ ": no space left on device", do: :failed, else: said)

  defp await_write({pid, ref}) do
    receive do
      {:writing, ^pid} -> :ok
      {:DOWN, ^ref, _, _, reason} -> raise "the save ended before it wrote: #{inspect(reason)}"
    after
      30_000 -> raise "the save never got to write"
    end
  end

  defp writing?({pid, _ref}) do
    receive do
      {:writing, ^pid} -> true
    after
      0 -> false
    end
  end

  defp savers, do: for({{:saves, _file}, savers} <- Process.get(), saver <- savers, do: saver)

  # --- the disk a save is on ----------------------------------------------------

  # A save stops before its first write, when nothing of the text is anywhere yet, nor of
  # the `.gitignore` that hides it. One killed leaves what it had half way through a write.
  defp write(test, file, text) do
    if Process.get(:steps) == nil do
      send(test, {:writing, self()})

      receive do
        {:go, outcome} -> Process.put(:outcome, outcome)
      after
        60_000 -> exit(:never_finished)
      end
    end

    half = binary_part(text, 0, div(byte_size(text), 2))

    case step() do
      :fail -> with :ok <- :file.write(file, half), do: {:error, :enospc}
      :kill -> with :ok <- :file.write(file, half), do: die()
      :ok -> :file.write(file, text)
    end
  end

  defp rename(from, to) do
    case {step(), Process.get(:outcome)} do
      {:fail, _} -> {:error, :enospc}
      {:kill, _} -> die()
      {:ok, :kill_renamed} -> with :ok <- File.rename(from, to), do: die()
      {:ok, _} -> File.rename(from, to)
    end
  end

  # What the save's next write or rename comes to.
  defp step do
    step = Process.get(:steps, 0) + 1
    Process.put(:steps, step)

    case Process.get(:outcome) do
      {how, ^step} -> how
      _ -> :ok
    end
  end

  defp die do
    Process.exit(self(), :kill)
    Process.sleep(60_000)
  end

  # --- what is there --------------------------------------------------------------

  defp look do
    names = File.ls!(at("")) ++ File.ls!(at("shut"))
    users = Enum.map(@users, &(&1 |> Path.split() |> hd()))

    %{
      files: for(file <- @files, seen = file(file), into: %{}, do: {file, seen}),
      other: file("other"),
      users: Enum.map(@users, &File.read!(at(&1))),
      beside: Enum.count(names -- users, &String.starts_with?(&1, ".hal-c2-save.")),
      git: added()
    }
  end

  # What a `git add -A` would take in now, with nothing added before.
  defp added do
    {said, 0} = git(["add", "-A", "--dry-run"])
    Enum.sort(for [_, file] <- Regex.scan(~r/^add '(.*)'$/m, said), do: file)
  end

  defp git(args) do
    System.cmd("git", args,
      cd: at(""),
      env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}],
      stderr_to_stdout: true
    )
  end

  defp file(name) do
    with {:ok, %File.Stat{mode: mode}} <- File.stat(at(name)) do
      mode = Bitwise.band(mode, 0o777)
      {File.read!(at(name)), if(mode in [0o600, 0o755], do: mode, else: :new)}
    else
      {:error, :enoent} -> nil
    end
  end

  defp at(file), do: Path.join(Process.get(:root), file)
end
