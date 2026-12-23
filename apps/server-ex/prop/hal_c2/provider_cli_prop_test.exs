defmodule HalC2.ProviderCliPropTest do
  @moduledoc """
  `HalC2.ProviderCli` against a model of what it was told and saw of each copy of Codex:
  mise's, the first and the second on the PATH, and the managed one. Each is a script that
  answers `--version` and starts, only answers `--version`, or fails at both. Copies are
  replaced, removed, and broken or mended with their file left as it was (as npm does when
  it adds the platform package beside a launcher), and Omarchy's dispatcher comes and goes,
  between looks, starts, refreshes and minutes passing. Some starts are left open meanwhile
  and end later, in any order, whatever happened to their copy.

  The promise: a start runs the first copy not known to fail and moves on past each that
  dies, so it answers whenever a copy not passed over works; a copy passed over stays so
  until its file changes, it answers after all, ten minutes pass, or the user refreshes; an
  end is held against the file that was started alone; copies that only died as they started
  never leave the provider without one; the dispatcher is run whenever it is there; and
  Settings names the copy that runs, with what each one ahead of it said. An instance that
  names the dispatcher and sets its own PATH runs the first copy there, whatever is known of
  it, and what comes of that says nothing of the copy; Settings and updates mean that copy.
  A start left open runs the copy it is judged by, whichever is chosen by then.

  A review started from mise's shim, or from the dispatcher with the shim behind it, runs the
  copy mise has at that moment and is refused when it has none, whatever was seen before
  (`HalC2.AgentSandbox.Shim`); it neither uses nor changes what the MC holds of the copies.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.AgentSandbox.Shim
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

    dirs = for copy <- [:dispatcher, :first, :second], do: Path.dirname(path(copy))
    HalC2.Prop.put_system_env("PATH", Enum.join(dirs, ":"))

    clock = :counters.new(1, [])
    HalC2.Prop.put_env(:provider_cli_prop_clock, clock)
    HalC2.Prop.put_env(:provider_cli_clock, fn -> :counters.get(clock, 1) end)

    mise = Path.join(home, "mise/mise")
    script(mise, ~s([ -f "#{path(:mise)}" ] || exit 1\necho "#{path(:mise)}"\n))
    HalC2.Prop.put_env(:provider_cli_mise, mise)
    File.mkdir_p!(Path.dirname(shim()))
    File.ln_s!(mise, shim())

    HalC2.Prop.start_services([HalC2.Settings])

    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "work" => %{
            "driver" => "codex",
            "environment" => [%{"name" => "PATH", "value" => own_path()}],
            "config" => %{"binaryPath" => path(:dispatcher)}
          }
        })
      )

    :persistent_term.erase({ProviderCli, :mise, "codex"})
  end

  # The other way round than the MC's.
  defp own_path,
    do: Enum.map_join([:dispatcher, :second, :first], ":", &Path.dirname(path(&1)))

  defp path(copy) do
    home = Application.get_env(:hal_c2, :home)

    case copy do
      :mise -> Path.join(home, "mise/installs/codex/bin/codex")
      :managed -> Path.join([Installation.managed_dir(), @managed, "bin/codex"])
      :dispatcher -> Path.join(home, "omarchy/agent-accounts/bin/codex")
      on_path -> Path.join([home, to_string(on_path), "codex"])
    end
  end

  # Not on the MC's PATH, so only a review meets it.
  defp shim, do: Path.join(Application.get_env(:hal_c2, :home), "mise/shims/codex")

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    # Put in place as an installer does, over the old one.
    File.write!(path <> ".new", "#!/bin/sh\n" <> body)
    File.chmod!(path <> ".new", 0o755)
    File.rename!(path <> ".new", path)
  end

  # --- model ---------------------------------------------------------------------------
  # `copies`: how each installed copy behaves and the number of its file. `checked` and
  # `starts`: what the MC holds of its `--version` and its last start, `{:ok | reason, when}`.
  # `mise`: `{when, whether it named its copy}`, nil before it was asked. `open`: starts not
  # ended yet, with the copy and file each ran. `files`: files written.

  @recheck 10

  def initial_state do
    %{
      copies: %{},
      checked: %{},
      starts: %{},
      mise: nil,
      open: [],
      dispatcher: false,
      now: 0,
      files: 0
    }
  end

  def command(state) do
    installed = Map.keys(state.copies)
    started = for {start, _copy, _file} <- state.open, do: start

    frequency(
      [
        {4, {:call, __MODULE__, :install, [oneof(@copies), behaviour(), state.files + 1]}},
        {4, {:call, __MODULE__, :start, []}},
        {3, {:call, __MODULE__, :look, []}},
        {1, {:call, __MODULE__, :dispatcher, [not state.dispatcher]}},
        {2, {:call, __MODULE__, :pass, [oneof([4, 6])]}},
        {1, {:call, __MODULE__, :refresh, []}},
        {2, {:call, __MODULE__, :review, [:shim]}}
      ] ++
        if(installed == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :change, [oneof(installed), behaviour()]}},
            {1, {:call, __MODULE__, :remove, [oneof(installed)]}},
            {3, {:call, __MODULE__, :begin, []}}
          ]
        ) ++
        if(state.dispatcher,
          do: [
            {2, {:call, __MODULE__, :start_on_own_path, []}},
            {2, {:call, __MODULE__, :review, [:dispatcher]}}
          ],
          else: []
        ) ++
        if(started == [],
          do: [],
          else: [{4, {:call, __MODULE__, :finish, [oneof(started), oneof([:opens, :dies])]}}]
        ) ++
        case for({start, copy, _file} <- state.open, runs?(state, copy), do: start) do
          [] -> []
          starts -> [{3, {:call, __MODULE__, :spawn_open, [oneof(starts)]}}]
        end
    )
  end

  defp behaviour, do: oneof([:works, :dies, :broken])

  # Whether a start of `copy` goes through the dispatcher and finds a file there.
  defp runs?(state, copy), do: state.dispatcher and is_map_key(state.copies, copy)

  def precondition(state, {:call, _, name, [copy | _]}) when name in [:change, :remove],
    do: is_map_key(state.copies, copy)

  def precondition(state, {:call, _, :begin, []}), do: state.copies != %{}
  def precondition(state, {:call, _, :start_on_own_path, []}), do: state.dispatcher
  def precondition(state, {:call, _, :review, [:dispatcher]}), do: state.dispatcher

  def precondition(state, {:call, _, :finish, [start, _]}),
    do: List.keymember?(state.open, start, 0)

  def precondition(state, {:call, _, :spawn_open, [start]}) do
    case List.keyfind(state.open, start, 0) do
      {_, copy, _file} -> runs?(state, copy)
      nil -> false
    end
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :install, [copy, behaviour, file]}),
    do: %{replaced(state, copy, {behaviour, file}) | files: file}

  def next_state(state, _result, {:call, _, :change, [copy, behaviour]}) do
    {_, file} = state.copies[copy]
    put_in(state.copies[copy], {behaviour, file})
  end

  def next_state(state, _result, {:call, _, :remove, [copy]}), do: replaced(state, copy, nil)
  def next_state(state, _result, {:call, _, :dispatcher, [on?]}), do: %{state | dispatcher: on?}

  def next_state(state, _result, {:call, _, :pass, [minutes]}),
    do: %{state | now: state.now + minutes}

  def next_state(state, _result, {:call, _, :refresh, []}) do
    opened = fn {_copy, {said, _at}} -> said == :ok end

    %{
      state
      | mise: with({_at, named?} <- state.mise, do: {nil, named?}),
        checked: Map.filter(state.checked, opened),
        starts: Map.filter(state.starts, opened)
    }
  end

  def next_state(state, start, {:call, _, :begin, []}) do
    case choose(state) do
      {nil, state} -> state
      {%{copy: copy}, state} -> %{state | open: [{start, copy, file(state, copy)} | state.open]}
    end
  end

  def next_state(state, _result, {:call, _, :finish, [start, ending]}),
    do: state |> finished(start, ending) |> elem(1)

  def next_state(state, _result, {:call, _, :start, []}), do: state |> started() |> elem(1)
  def next_state(state, _result, {:call, _, :look, []}), do: state |> seen() |> elem(1)
  def next_state(state, _result, {:call, _, :start_on_own_path, []}), do: state
  def next_state(state, _result, {:call, _, :spawn_open, [_start]}), do: state
  def next_state(state, _result, {:call, _, :review, [_from]}), do: state

  def postcondition(state, {:call, _, :start, []}, result),
    do: result == state |> started() |> elem(0)

  def postcondition(state, {:call, _, :look, []}, result),
    do: result == state |> seen() |> elem(0)

  def postcondition(state, {:call, _, :finish, [start, ending]}, result),
    do: result == state |> finished(start, ending) |> elem(0)

  def postcondition(state, {:call, _, :start_on_own_path, []}, result) do
    result ==
      case Enum.find([:second, :first], &is_map_key(state.copies, &1)) do
        nil -> {:none, :none}
        copy -> {copy, ran(state, copy)}
      end
  end

  def postcondition(state, {:call, _, :spawn_open, [start]}, result) do
    {_, copy, _file} = List.keyfind(state.open, start, 0)
    result == ran(state, copy)
  end

  def postcondition(state, {:call, _, :review, [_from]}, result) do
    result == if is_map_key(state.copies, :mise), do: ran(state, :mise), else: :refused
  end

  def postcondition(_state, _call, _result), do: true

  # What running `copy` itself gives.
  defp ran(state, copy),
    do: if(match?({:works, _}, state.copies[copy]), do: {:answers, copy}, else: :fails)

  # A new file at `copy`, or none: nothing is known of it.
  defp replaced(state, copy, now) do
    %{
      state
      | copies:
          if(now, do: Map.put(state.copies, copy, now), else: Map.delete(state.copies, copy)),
        checked: Map.delete(state.checked, copy),
        starts: Map.delete(state.starts, copy)
    }
  end

  defp file(state, copy), do: with({_behaviour, file} <- state.copies[copy], do: file)

  # Which copy a start ends with, and how.
  defp started(state) do
    case choose(state) do
      {nil, state} ->
        {:none, state}

      {%{copy: copy}, state} ->
        {behaviour, file} = state.copies[copy]

        if behaviour == :works do
          {{:answers, copy, state.dispatcher}, ended(state, copy, file, :ok)}
        else
          case moves_on(ended(state, copy, file, says(behaviour)), copy, file) do
            {:next, state} -> started(state)
            {:none, state} -> {{:fails, copy, state.dispatcher}, state}
          end
        end
    end
  end

  # How a start left open ends: what the MC says of it, and holds of its copy.
  defp finished(state, start, ending) do
    {{_, copy, file}, open} = List.keytake(state.open, start, 0)
    state = %{state | open: open}

    case ending do
      :opens -> {:ok, ended(state, copy, file, :ok)}
      :dies -> state |> ended(copy, file, says(:dies)) |> moves_on(copy, file)
    end
  end

  # An end says something of the file that ran, unless another took its place.
  defp ended(state, copy, file, said) do
    if file(state, copy) == file,
      do: put_in(state.starts[copy], {said, state.now}),
      else: state
  end

  defp moves_on(state, copy, file) do
    case choose(state) do
      {%{state: :works, copy: next}, state} ->
        {if({next, file(state, next)} == {copy, file}, do: :none, else: :next), state}

      {_, state} ->
        {:none, state}
    end
  end

  # What a look at the provider shows: the copy that runs, through the dispatcher or not,
  # whether its first session is waited for, and what Settings says.
  defp seen(state) do
    case choose(state) do
      {nil, state} ->
        {{:none, false, false, nil}, state}

      {%{state: :broken} = choice, state} ->
        {{choice.copy, state.dispatcher, false, {:error, choice.skipped}}, state}

      {choice, state} ->
        {skipped, state} = passed_by(choice, state)
        # The reason ends with the version of the one in use.
        state = if skipped == [], do: state, else: state |> version(choice.copy) |> elem(1)

        waited? =
          choice.state == :works and not choice.sole and
            not match?({:ok, _}, state.starts[choice.copy])

        {{choice.copy, state.dispatcher, waited?, {:ok, skipped}}, state}
    end
  end

  # With mise's copy running, the PATH's first is what a terminal runs.
  defp passed_by(%{copy: :mise, sole: false, skipped: []}, state) do
    with copy when copy != nil <- Enum.find([:first, :second], &is_map_key(state.copies, &1)),
         {{_, said}, state} <- judge(state, copy) do
      {[{copy, said}], state}
    else
      {:works, state} -> {[], state}
      nil -> {[], state}
    end
  end

  defp passed_by(choice, state), do: {choice.skipped, state}

  defp choose(state) do
    state = ask_mise(state)
    {_at, mise?} = state.mise

    case for c <- @copies, state.copies[c], c != :mise or mise?, do: c do
      [] -> {nil, state}
      [copy] -> {%{copy: copy, state: :works, sole: true, skipped: []}, state}
      copies -> first_working(copies, [], state)
    end
  end

  # What mise said stands for ten minutes, or until the copy it named is gone.
  defp ask_mise(state) do
    installed? = is_map_key(state.copies, :mise)

    case state.mise do
      {at, named?} when at != nil and state.now - at < @recheck and (installed? or not named?) ->
        state

      _ ->
        %{state | mise: {state.now, installed?}}
    end
  end

  defp first_working([], bad, state) do
    said = for {copy, {_, said}} <- bad, do: {copy, said}

    choice =
      case Enum.find_index(bad, &match?({_, {:died, _}}, &1)) do
        nil -> %{copy: said |> hd() |> elem(0), state: :broken, skipped: said}
        at -> %{copy: said |> Enum.at(at) |> elem(0), state: :died, skipped: Enum.take(said, at)}
      end

    {Map.put(choice, :sole, false), state}
  end

  defp first_working([copy | rest], bad, state) do
    case judge(state, copy) do
      {:works, state} ->
        skipped = for {copy, {_, said}} <- bad, do: {copy, said}
        {%{copy: copy, state: :works, sole: false, skipped: skipped}, state}

      {why, state} ->
        first_working(rest, bad ++ [{copy, why}], state)
    end
  end

  defp judge(state, copy) do
    case held(state.starts[copy], state) do
      :ok ->
        {:works, state}

      died ->
        case version(state, copy) do
          {:ok, state} -> {if(died, do: {:died, died}, else: :works), state}
          {broken, state} -> {{:broken, died || broken}, state}
        end
    end
  end

  defp version(state, copy) do
    case held(state.checked[copy], state) do
      nil ->
        said = if match?({:broken, _}, state.copies[copy]), do: says(:broken), else: :ok
        {said, put_in(state.checked[copy], {said, state.now})}

      said ->
        {said, state}
    end
  end

  # A failure is held for ten minutes, a success until the file changes.
  defp held({:ok, _at}, _state), do: :ok
  defp held({said, at}, state) when state.now - at < @recheck, do: said
  defp held(_, _state), do: nil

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

  @doc "Omarchy's dispatcher, first on the PATH: runs the next `codex` there."
  def dispatcher(false), do: File.rm!(path(:dispatcher))

  def dispatcher(true) do
    script(path(:dispatcher), """
    IFS=:
    for dir in $PATH; do
      [ "$dir" = "${0%/*}" ] || [ ! -x "$dir/codex" ] || exec "$dir/codex" "$@"
    done
    exit 127
    """)
  end

  def pass(minutes),
    do: :counters.add(Application.get_env(:hal_c2, :provider_cli_prop_clock), 1, minutes * 60_000)

  def refresh, do: ProviderCli.forget()

  @doc "A start that goes on while other things happen."
  def begin,
    do: ProviderCli.starting("codex", ProviderCli.command("codex", ["codex", "app-server"]))

  def finish(start, :opens), do: ProviderCli.worked(start)
  def finish(start, :dies), do: ProviderCli.failover(start, exited(1, "Error: #{says(:dies)}"))

  @doc "Starts Codex as the adapters do: again with the next copy while one takes over."
  def start(left \\ length(@copies))
  def start(0), do: :never_ends

  def start(left) do
    case ProviderCli.command("codex", ["codex", "app-server"]) do
      ["codex" | _] ->
        :none

      [exe | args] = argv ->
        started = ProviderCli.starting("codex", argv)
        env = ProviderCli.env(argv, [], started)

        case System.cmd(exe, args, stderr_to_stdout: true, env: env) do
          {said, 0} ->
            ProviderCli.worked(started)
            {:answers, said |> String.trim() |> String.to_existing_atom(), dispatched?(exe)}

          {said, status} ->
            case ProviderCli.failover(started, exited(status, said)) do
              :next -> start(left - 1)
              :none -> {:fails, copy(started.cli), dispatched?(exe)}
            end
        end
    end
  end

  @doc "Runs the program of a `start` begun earlier, through the dispatcher."
  def spawn_open(start) do
    argv = [path(:dispatcher), "app-server"]
    run(argv, ProviderCli.env(argv, [], start))
  end

  @doc """
  Starts Codex for the instance that names the dispatcher and sets its own PATH: the copy
  HAL-C2 takes it to run, and what comes of it.
  """
  def start_on_own_path do
    [exe | args] = argv = ProviderCli.command("work", [path(:dispatcher), "app-server"])
    nil = ProviderCli.starting("work", argv)
    env = ProviderCli.env(argv, Enum.to_list(HalC2.Settings.instance_env("work")))
    target = ProviderCli.target("work", exe)
    {if(dispatched?(target), do: :none, else: copy(target)), run([exe | args], env)}
  end

  @doc "Starts a review's Codex from mise's shim, or from the dispatcher with the shim behind it."
  def review(from) do
    exe = if from == :shim, do: shim(), else: path(:dispatcher)
    env = [{"PATH", Enum.map_join([path(:dispatcher), shim()], ":", &Path.dirname/1)}]
    reviewed = Path.join(Application.get_env(:hal_c2, :home), "reviewed")

    case Shim.resolve([exe, "app-server"], env, [reviewed]) do
      {:ok, %{argv: argv, env: env}} -> run(argv, env)
      {:error, "The review did not start: " <> _} -> :refused
    end
  end

  defp run([exe | args], env) do
    case System.cmd(exe, args, stderr_to_stdout: true, env: env) do
      {said, 0} -> {:answers, said |> String.trim() |> String.to_existing_atom()}
      {_said, 127} -> :none
      {_said, _status} -> :fails
    end
  end

  defp exited(status, said), do: {:shutdown, {:exited, status, said}}
  defp dispatched?(exe), do: exe == path(:dispatcher)

  def look do
    [exe | _] = argv = ProviderCli.command("codex", ["codex", "app-server"])
    cli = ProviderCli.target("codex", exe)
    shown = shown(cli)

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

    waited? = "codex" |> ProviderCli.starting(argv) |> ProviderCli.unproven?()
    {copy(cli), dispatched?(exe), waited?, status}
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
