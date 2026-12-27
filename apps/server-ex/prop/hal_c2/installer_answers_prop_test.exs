defmodule HalC2.InstallerAnswersPropTest do
  @moduledoc """
  What the MC knows of the release a package manager would install
  (`HalC2.ProviderUpdates`), over any order of releases Homebrew publishes, a Homebrew that
  cannot say, clients listing the providers, refreshes by hand, manifests that change, time
  that passes, and the provider or its update checks turned off and on:

  - listing the providers shows what Homebrew last said, and asks it in the background only
    when that is over an hour old or it was never asked;
  - a refresh by hand asks it there and then, however fresh the last answer;
  - a Homebrew that cannot say leaves what it said before;
  - with the provider or its update checks off nothing is asked, and no release is shown.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderUpdates

  @moduletag timeout: :infinity
  @hour :timer.hours(1)
  # Listing answers before Homebrew does; one that takes longer than this fails the case.
  @answer_ms 10_000

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a listing asks Homebrew at most hourly, and a refresh by hand always",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              end_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # Codex 0.1.0 in the Homebrew of the case's own home, whose `brew` answers with the
  # release in `stable` and logs that it was asked.
  defp start_case do
    home = HalC2.Prop.scratch_home("installer-answers")
    keg = Path.join(home, "Cellar/codex/0.1.0/bin/codex")
    for dir <- [Path.dirname(keg), Path.join(home, "bin")], do: File.mkdir_p!(dir)
    File.write!(keg, "#!/bin/sh\nexit 1\n")

    File.write!(brew(), """
    #!/bin/sh
    cd "$(dirname "$0")/.."
    echo "$*" >> asked
    [ -f stable ] && printf '{"formulae":[{"versions":{"stable":"%s"}}]}' "$(cat stable)"
    """)

    for file <- [keg, brew()], do: File.chmod!(file, 0o755)
    File.ln_s!(keg, codex())
    HalC2.Prop.put_system_env("PATH", Path.dirname(brew()) <> ":" <> System.get_env("PATH"))
    HalC2.Prop.put_env(:codex_command, [codex()])
    HalC2.Prop.put_env(:provider_update_checks, true)
    HalC2.Prop.start_services([HalC2.Settings])
    :ok = HalC2.Settings.watch(self())
    # The MC has read which version is installed.
    :persistent_term.put({HalC2.Codex.Provider, :version}, %{codex() => "0.1.0"})
  end

  defp end_case do
    for key <- [
          {ProviderUpdates, key()},
          {ProviderUpdates, key(), :reading},
          {ProviderUpdates, "codex", :offered},
          {HalC2.Codex.Provider, :version}
        ],
        do: :persistent_term.erase(key)

    HalC2.Prop.stop_services()
  end

  # `said` is what Homebrew last said, and `asked` how many milliseconds ago it was asked,
  # nil when it never was. `stable` is nil while it cannot say.
  def initial_state,
    do: %{stable: nil, said: nil, asked: nil, checks: true, enabled: true}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :publish, [oneof([nil, "0.1.0", "0.2.0", "0.3.0"])]}},
      {6, {:call, __MODULE__, :list, []}},
      {3, {:call, __MODULE__, :refresh, []}},
      {1, {:call, __MODULE__, :new_manifest, []}},
      {4, {:call, __MODULE__, :pass, [elements([:timer.minutes(25), :timer.minutes(61)])]}},
      {1, {:call, __MODULE__, :checks, [boolean()]}},
      {1, {:call, __MODULE__, :enabled, [boolean()]}}
    ])
  end

  # --- commands ---------------------------------------------------------------------------

  def publish(nil), do: File.rm(home("stable"))
  def publish(version), do: File.write!(home("stable"), version)

  # What a client is shown, how often Homebrew was asked for it, and what it said by then.
  def list do
    shown = advisory()
    answered()
    {shown, asks()}
  end

  def refresh do
    :ok = ProviderUpdates.reread_installers(["codex"])
    {advisory(), asks()}
  end

  def new_manifest do
    :ok = ProviderUpdates.reread_latest()
    {advisory(), asks()}
  end

  def pass(ms) do
    with {answer, read_at} <- :persistent_term.get({ProviderUpdates, key()}, nil),
         do: :persistent_term.put({ProviderUpdates, key()}, {answer, read_at - ms})
  end

  def checks(on), do: set("enableProviderUpdateChecks", on)
  def enabled(on), do: set("providers", %{"codex" => %{"enabled" => on}})

  defp set(name, value) do
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, name, value))
    :ok
  end

  # --- the model --------------------------------------------------------------------------

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :publish, [version]}), do: %{state | stable: version}
  def next_state(state, _result, {:call, _, :checks, [on]}), do: %{state | checks: on}
  def next_state(state, _result, {:call, _, :enabled, [on]}), do: %{state | enabled: on}

  def next_state(state, _result, {:call, _, :pass, [ms]}),
    do: %{state | asked: state.asked && state.asked + ms}

  # A refresh asks, and a listing after it finds a fresh answer.
  def next_state(state, _result, {:call, _, name, []}),
    do: if(asks?(state, name), do: ask(state), else: state)

  # A listing never waits, so what it shows is from before it asked.
  def postcondition(state, {:call, _, name, []} = call, {{status, shown}, asks}) do
    after_it = next_state(state, nil, call)
    said = if(name == :list, do: state.said, else: after_it.said)
    release = if on?(state), do: said

    asks == if(asks?(state, name), do: 1, else: 0) and shown == release and
      status == status(release)
  end

  def postcondition(_state, _call, _result), do: true

  defp on?(state), do: state.checks and state.enabled

  defp asks?(state, :list),
    do: on?(state) and (state.asked == nil or state.asked > @hour)

  defp asks?(state, _by_hand), do: on?(state)

  defp ask(state), do: %{state | said: state.stable || state.said, asked: 0}

  defp status(nil), do: "unknown"
  defp status("0.1.0"), do: "current"
  defp status(_newer), do: "behind_latest"

  # --- what the MC is given -----------------------------------------------------------------

  defp home(file), do: Path.join(Application.get_env(:hal_c2, :home), file)
  defp brew, do: home("bin/brew")
  defp codex, do: home("bin/codex")
  defp key, do: {:homebrew, brew(), "--formula", "codex"}

  defp advisory do
    advisory = ProviderUpdates.advisory("codex", codex(), "0.1.0")
    {advisory["status"], advisory["latestVersion"]}
  end

  # Waits for a read under way to end, which is announced.
  defp answered do
    if :persistent_term.get({ProviderUpdates, key(), :reading}, false) do
      receive do
        {:hal_c2_providers_changed, _} -> answered()
      after
        @answer_ms -> raise "Homebrew was not done answering"
      end
    end
  end

  # How often Homebrew was asked since the last count.
  defp asks do
    case File.read(home("asked")) do
      {:ok, log} ->
        File.rm!(home("asked"))
        assert log =~ ~r/\A(info --json=v2 --formula codex\n)+\z/
        log |> String.split("\n", trim: true) |> length()

      {:error, :enoent} ->
        0
    end
  end
end
