defmodule HalC2.CodexLateChecksPropTest do
  @moduledoc """
  Checks of Codex instances (`HalC2.Codex.Provider.load/1`) that overlap each other and
  changes of the settings, against a model of which check speaks for an instance. Two added
  instances run one of two Codex binaries, are pointed at the other, removed and added
  again, and are checked while earlier checks still wait for their Codex, which then passes
  listing a model of that check's own, or dies.

  Whatever order the checks end in, an instance shows what the check that began last found,
  and that only while the instance has the settings it began with: one that ends after a
  later one began, or after its instance changed or went, changes nothing, neither the
  status, the models nor the check kept for the next start of the MC.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.LastCheck
  alias HalC2.Codex.Provider

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids ["codex_a", "codex_b"]
  @binaries ["one", "two"]
  @wait 20_000

  property "an instance shows what the last check of its settings found",
    numtests: HalC2.Prop.numtests(25),
    max_size: 16 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("codex-late-checks")
            HalC2.Prop.start_services([HalC2.Settings])
            for name <- @binaries, do: codex(home, name)
            HalC2.PersistentTerm.put({__MODULE__, :home}, home)
            forget()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              # No Codex is left waiting.
              for {n, _} <- Process.get(:checks, %{}), do: finish(n, :dies)
              forget()
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # Per instance: its binary (nil when it is not there), the number of the check that
  # began last, what the last check that counted found, and what one that passed left for
  # the next start, with its binary. `waiting` has the checks whose Codex waits, by number.
  def initial_state do
    none = %{binary: nil, last: nil, found: nil, listed: nil, kept: nil}
    %{ids: Map.new(@ids, &{&1, none}), waiting: %{}, n: 1}
  end

  def command(s) do
    there = for {id, %{binary: b}} <- s.ids, b != nil, do: id

    frequency(
      [{3, {:call, __MODULE__, :save, [oneof(@ids), oneof(@binaries)]}}] ++
        if(there != [],
          do: [
            {5, {:call, __MODULE__, :check, [oneof(there), s.n]}},
            {1, {:call, __MODULE__, :remove, [oneof(there)]}}
          ],
          else: []
        ) ++
        if(s.waiting != %{},
          do: [
            {5, {:call, __MODULE__, :finish, [oneof(Map.keys(s.waiting)), oneof([:ok, :dies])]}}
          ],
          else: []
        )
    )
  end

  # Three checks at most wait at once, each a process of its own.
  def precondition(s, {:call, _, :check, [id, n]}),
    do: s.ids[id].binary != nil and n == s.n and map_size(s.waiting) < 3

  def precondition(s, {:call, _, :remove, [id]}), do: s.ids[id].binary != nil
  def precondition(s, {:call, _, :finish, [n, _]}), do: is_map_key(s.waiting, n)
  def precondition(_s, _call), do: true

  def next_state(s, _, {:call, _, :save, [id, binary]}), do: put_in(s.ids[id].binary, binary)
  def next_state(s, _, {:call, _, :remove, [id]}), do: put_in(s.ids[id].binary, nil)

  def next_state(s, _, {:call, _, :check, [id, n]}) do
    s = put_in(s.ids[id].last, n)
    %{s | waiting: Map.put(s.waiting, n, {id, s.ids[id].binary}), n: n + 1}
  end

  def next_state(s, _, {:call, _, :finish, [n, how]}) do
    {{id, binary}, waiting} = Map.pop(s.waiting, n)
    s = %{s | waiting: waiting}

    case {s.ids[id], how} do
      {%{last: ^n, binary: ^binary}, :ok} ->
        update_in(s.ids[id], &%{&1 | found: :ok, listed: n, kept: {binary, n}})

      {%{last: ^n, binary: ^binary}, :dies} ->
        update_in(s.ids[id], &%{&1 | found: {:died, n}, kept: nil})

      _late ->
        s
    end
  end

  def postcondition(s, call, result) do
    s = next_state(s, result, call)
    Enum.all?(@ids, &(shown(&1) == expected(s.ids[&1])))
  end

  defp expected(one) do
    kept = with {binary, n} when binary == one.binary <- one.kept, do: n, else: (_ -> nil)
    {one.found, one.listed, kept}
  end

  defp shown(id) do
    model = fn models ->
      with [%{"slug" => "model-" <> n} | _] <- models, do: String.to_integer(n)
    end

    found =
      case Provider.check_state(id) do
        :pending -> nil
        :ok -> :ok
        :failed -> {:died, died(id)}
      end

    kept = if HalC2.Settings.known_instance?(id, "codex"), do: LastCheck.read(id)
    {found, model.(Provider.listed_models(id)), model.(kept["models"])}
  end

  # Which check's Codex the failure an instance has names.
  defp died(id) do
    %{"message" => message} = :persistent_term.get({Provider, :status})[id]
    [_, n] = Regex.run(~r/check (\d+) died/, message)
    String.to_integer(n)
  end

  # --- commands ---------------------------------------------------------------

  def save(id, binary) do
    config = %{"binaryPath" => path(binary), "homePath" => Path.join(home(), "codex-home")}
    put(&Map.put(&1, id, %{"driver" => "codex", "config" => config}))
  end

  def remove(id), do: put(&Map.delete(&1, id))

  defp put(fun) do
    {settings, version} = HalC2.Settings.get()
    instances = fun.(settings["providerInstances"] || %{})
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "providerInstances", instances), version)
    :ok
  end

  # Returns once the check's Codex runs and waits, which it says on `started`. The number of
  # the check is in a file by then, which that Codex took for its own.
  def check(id, n) do
    File.write!(Path.join(home(), "next"), "#{n}")
    for name <- ["started", "go-#{n}"], do: fifo(name)
    {pid, ref} = spawn_monitor(fn -> Provider.load(id) end)
    Process.put(:checks, Map.put(Process.get(:checks, %{}), n, {pid, ref}))
    {out, 0} = System.cmd("timeout", ["20", "cat", Path.join(home(), "started")])
    ^n = out |> String.trim() |> String.to_integer()
    :ok
  end

  def finish(n, how) do
    {{_pid, ref}, checks} = Map.pop(Process.get(:checks), n)
    Process.put(:checks, checks)
    File.write!(Path.join(home(), "go-#{n}"), "#{how}\n")

    receive do
      {:DOWN, ^ref, :process, _, :normal} -> :ok
    after
      @wait -> flunk("check #{n} did not end")
    end
  end

  # --- the real side ------------------------------------------------------------

  defp home, do: :persistent_term.get({__MODULE__, :home})
  defp path(binary), do: Path.join([home(), binary, "codex"])

  defp fifo(name) do
    path = Path.join(home(), name)
    unless File.exists?(path), do: {_, 0} = System.cmd("mkfifo", [path])
  end

  # An app-server that waits for the case before it answers anything.
  defp codex(home, name) do
    path = Path.join([home, name, "codex"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "codex-cli 0.160.0"; exit 0; fi
    cd "$(dirname "$0")/.."
    n=$(cat next)
    echo "$n" > started
    read how < "go-$n"
    if [ "$how" = dies ]; then echo "check $n died" >&2; exit 3; fi
    while read -r line; do
      id=$(echo "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
      [ -n "$id" ] || continue
      case "$line" in
        *model/list*) result="{\\"data\\":[{\\"model\\":\\"model-$n\\",\\"isDefault\\":true}]}" ;;
        *) result="{}" ;;
      esac
      echo "{\\"id\\":$id,\\"result\\":$result}"
    done
    """)

    File.chmod!(path, 0o755)
  end

  defp forget do
    for id <- @ids do
      Provider.record_check(id, nil)
      Provider.record_models(id, nil)
    end
  end
end
