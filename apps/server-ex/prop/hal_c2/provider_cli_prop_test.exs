defmodule HalC2.ProviderCliPropTest do
  @moduledoc """
  `HalC2.ProviderCli` against a model of what it was told and saw of each copy of Codex:
  mise's, the first and the second on the PATH, and the managed one. Each is a script that
  answers `--version` and starts, only answers `--version`, or fails at both. Copies are
  replaced, removed, and broken or mended with their file left as it was (as npm does when
  it adds the platform package beside a launcher), between looks, starts and refreshes.

  The promise: a start runs the first copy not known to fail and moves on past each that
  dies, so it answers whenever a copy not passed over works; a copy passed over stays so until its file
  changes, it answers after all, or the user refreshes; and Settings names the copy that
  runs, with what each one ahead of it said.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.Installation
  alias HalC2.ProviderCli

  @moduletag timeout: :infinity

  # In the order they are tried.
  @copies [:mise, :first, :second, :managed]
  @managed "1.0.0"
  @target "x86_64-unknown-linux-musl"

  property "a start runs the first copy that works, and Settings says which and why",
    numtests: HalC2.Prop.numtests(300),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("provider-cli")

    dirs = for copy <- [:first, :second], do: Path.dirname(path(copy))
    HalC2.Prop.put_system_env("PATH", Enum.join(dirs, ":"))

    mise = Path.join(home, "mise/mise")
    script(mise, ~s([ -f "#{path(:mise)}" ] || exit 1\necho "#{path(:mise)}"\n))
    HalC2.Prop.put_env(:provider_cli_mise, mise)

    HalC2.Prop.start_services([HalC2.Settings])
    ProviderCli.forget()
  end

  defp path(copy) do
    home = Application.get_env(:hal_c2, :home)

    case copy do
      :mise -> Path.join(home, "mise/installs/codex/bin/codex")
      :managed -> Path.join([Installation.managed_dir(), @managed, "bin/codex"])
      on_path -> Path.join([home, to_string(on_path), "codex"])
    end
  end

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    # Put in place as an installer does, over the old one.
    File.write!(path <> ".new", "#!/bin/sh\n" <> body)
    File.chmod!(path <> ".new", 0o755)
    File.rename!(path <> ".new", path)
  end

  # --- model ---------------------------------------------------------------------------
  # `copies`: how each installed copy behaves. `known`: what the MC holds of it, `:ok` or
  # the reason it is passed over. `opened`: the copies that opened a session. `mise`:
  # whether mise named its copy when last asked, nil before that. `files`: files written.

  def initial_state, do: %{copies: %{}, known: %{}, opened: [], mise: nil, files: 0}

  def command(state) do
    installed = Map.keys(state.copies)

    frequency(
      [
        {4, {:call, __MODULE__, :install, [oneof(@copies), behaviour(), state.files + 1]}},
        {4, {:call, __MODULE__, :start, []}},
        {3, {:call, __MODULE__, :look, []}},
        {1, {:call, __MODULE__, :refresh, []}}
      ] ++
        if(installed == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :change, [oneof(installed), behaviour()]}},
            {1, {:call, __MODULE__, :remove, [oneof(installed)]}}
          ]
        )
    )
  end

  defp behaviour, do: oneof([:works, :dies, :broken])

  def precondition(state, {:call, _, name, [copy | _]}) when name in [:change, :remove],
    do: is_map_key(state.copies, copy)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :install, [copy, behaviour, files]}) do
    %{
      state
      | copies: Map.put(state.copies, copy, behaviour),
        known: Map.delete(state.known, copy),
        opened: List.delete(state.opened, copy),
        files: files
    }
  end

  def next_state(state, _result, {:call, _, :change, [copy, behaviour]}),
    do: put_in(state.copies[copy], behaviour)

  def next_state(state, _result, {:call, _, :remove, [copy]}) do
    %{
      state
      | copies: Map.delete(state.copies, copy),
        known: Map.delete(state.known, copy),
        opened: List.delete(state.opened, copy)
    }
  end

  def next_state(state, _result, {:call, _, :refresh, []}),
    do: %{state | mise: nil, known: Map.filter(state.known, fn {_, said} -> said == :ok end)}

  def next_state(state, _result, {:call, _, :start, []}), do: state |> started() |> elem(1)
  def next_state(state, _result, {:call, _, :look, []}), do: state |> seen() |> elem(1)

  def postcondition(state, {:call, _, :start, []}, result),
    do: result == state |> started() |> elem(0)

  def postcondition(state, {:call, _, :look, []}, result),
    do: result == state |> seen() |> elem(0)

  def postcondition(_state, _call, _result), do: true

  # Which copy a start ends with, and how.
  defp started(state) do
    {choice, state} = choose(state)

    cond do
      choice == nil ->
        {:none, state}

      state.copies[choice.copy] == :works ->
        opened = if choice.sole, do: state.opened, else: Enum.uniq([choice.copy | state.opened])
        known = if choice.sole, do: state.known, else: Map.put(state.known, choice.copy, :ok)
        {{:answers, choice.copy}, %{state | opened: opened, known: known}}

      choice.sole ->
        {{:fails, choice.copy}, state}

      true ->
        state = put_in(state.known[choice.copy], says(state.copies[choice.copy]))

        case choose(state) do
          {%{works: true}, state} -> started(state)
          {_, state} -> {{:fails, choice.copy}, state}
        end
    end
  end

  # What a look at the provider shows: the copy that runs, whether its first session is
  # waited for, and what Settings says.
  defp seen(state) do
    case choose(state) do
      {nil, state} ->
        {{:none, false, nil}, state}

      {%{works: false} = choice, state} ->
        {{choice.copy, false, {:error, choice.skipped}}, state}

      {choice, state} ->
        {skipped, state} = passed_by(choice, state)
        waited? = not choice.sole and choice.copy not in state.opened
        {{choice.copy, waited?, {:ok, skipped}}, state}
    end
  end

  # With mise's copy running, the PATH's first is what a terminal runs.
  defp passed_by(%{copy: :mise, sole: false, skipped: []}, state) do
    case Enum.find([:first, :second], &is_map_key(state.copies, &1)) do
      nil ->
        {[], state}

      copy ->
        state = probe(state, copy)
        said = state.known[copy]
        {if(said == :ok, do: [], else: [{copy, said}]), state}
    end
  end

  defp passed_by(choice, state), do: {choice.skipped, state}

  defp choose(state) do
    installed? = is_map_key(state.copies, :mise)
    # Mise is asked once, and again when the copy it named is gone.
    state = %{state | mise: if(state.mise == false, do: false, else: installed?)}
    copies = for c <- @copies, state.copies[c], c != :mise or state.mise, do: c

    case copies do
      [] -> {nil, state}
      [copy] -> {%{copy: copy, works: true, sole: true, skipped: []}, state}
      _ -> first_working(copies, hd(copies), [], state)
    end
  end

  defp first_working([], first, skipped, state),
    do: {%{copy: first, works: false, sole: false, skipped: skipped}, state}

  defp first_working([copy | rest], first, skipped, state) do
    state = probe(state, copy)

    case state.known[copy] do
      :ok -> {%{copy: copy, works: true, sole: false, skipped: skipped}, state}
      said -> first_working(rest, first, skipped ++ [{copy, said}], state)
    end
  end

  defp probe(state, copy) do
    said = if state.copies[copy] == :broken, do: says(:broken), else: :ok
    %{state | known: Map.put_new(state.known, copy, said)}
  end

  defp says(:broken), do: "missing package"
  defp says(:dies), do: "cannot start"

  # --- commands ------------------------------------------------------------------------

  @doc "Puts a new file at `copy`; `files` makes it one of a kind, whatever the clock says."
  def install(copy, behaviour, files) do
    change(copy, behaviour)

    script(path(copy), """
    # #{String.duplicate("-", files)}
    read -r behaviour < "${0%/*}/behaviour"
    [ $behaviour = broken ] && { echo "Error: #{says(:broken)}" >&2; exit 1; }
    [ "$1" = --version ] && { echo "codex-cli 1.0.0"; exit 0; }
    [ $behaviour = dies ] && { echo "Error: #{says(:dies)}" >&2; exit 1; }
    echo #{copy}
    """)

    if copy == :managed, do: record_managed()
    :ok
  end

  @doc "`copy` behaves differently from now on, its own file untouched."
  def change(copy, behaviour) do
    file = Path.join(Path.dirname(path(copy)), "behaviour")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "#{behaviour}\n")
  end

  def remove(:managed), do: File.rm_rf!(Installation.managed_dir())
  def remove(copy), do: File.rm!(path(copy))

  def refresh, do: ProviderCli.forget()

  @doc "Starts Codex as the adapters do: again with the next copy while one takes over."
  def start(left \\ length(@copies))
  def start(0), do: :never_ends

  def start(left) do
    case ProviderCli.command("codex", ["codex", "app-server"]) do
      ["codex" | _] ->
        :none

      [exe | args] = argv ->
        case System.cmd(exe, args, stderr_to_stdout: true) do
          {_, 0} ->
            ProviderCli.worked(argv)
            {:answers, copy(exe)}

          {said, status} ->
            case ProviderCli.failover("codex", argv, {:shutdown, {:exited, status, said}}) do
              :next -> start(left - 1)
              :none -> {:fails, copy(exe)}
            end
        end
    end
  end

  def look do
    [exe | _] = argv = ProviderCli.command("codex", ["codex", "app-server"])
    shown = shown(exe)

    status =
      case ProviderCli.status("codex", argv) do
        {:ok, %{"path" => ^shown, "skipped" => skipped}} ->
          [skipped, _using] = String.split(skipped, ". Using ")
          {:ok, reasons(skipped)}

        {:ok, %{"path" => ^shown}} ->
          {:ok, []}

        {:error, "No installed codex works. " <> skipped} ->
          {:error, skipped |> String.trim_trailing(".") |> reasons()}

        nil ->
          nil
      end

    {copy(exe), ProviderCli.unproven?(argv), status}
  end

  defp reasons(text) do
    for reason <- String.split(text, "; ") do
      [path, said] = String.split(reason, ": ", parts: 2)
      {copy(path), said}
    end
  end

  defp copy("codex"), do: :none
  defp copy(exe), do: Enum.find(@copies, exe, &(exe in [path(&1), shown(path(&1))]))

  # The user's home folder is written `~`.
  defp shown(path), do: ProviderCli.binary(path, [])["path"]

  defp record_managed do
    dir = Path.join(Installation.managed_dir(), @managed)
    script(Path.join(dir, "bin/codex-code-mode-host"), "exit 0\n")
    script(Path.join(dir, "codex-path/rg"), "exit 0\n")

    records = %{
      "#{@managed}/codex-package.json" => %{
        "layoutVersion" => 1,
        "version" => @managed,
        "target" => @target,
        "entrypoint" => "bin/codex"
      },
      "#{@managed}/.install-complete.json" => %{"version" => @managed, "target" => @target},
      "active.json" => %{"version" => @managed}
    }

    for {name, record} <- records,
        do: File.write!(Path.join(Installation.managed_dir(), name), JSON.encode!(record))
  end
end
