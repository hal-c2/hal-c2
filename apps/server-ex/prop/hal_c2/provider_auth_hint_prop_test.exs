defmodule HalC2.ProviderAuthHintPropTest do
  @moduledoc """
  What an Antigravity sign-in (`HalC2.ProviderAuth`) tells the user while it has no Google
  link, whatever order its runtime's start, its link, the two timers and its end come in.
  A hint shows only in the running sign-in that still waits for its link, the one about a
  runtime that has not started only until it has, and one of an earlier sign-in never. A
  sign-in that runs out of time without its link says which of the two it waited for; one
  with a link expired on the user.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderAuth

  @moduletag timeout: :infinity
  @instance "antigravity"
  @starting "Starting Google sign-in."
  @waiting "Open the Google sign-in link. If you are remote, paste the redirect URL here."
  @cancelled "Google sign-in was cancelled."

  defmodule Stub do
    @moduledoc false
    # Stands in for `HalC2.Acp.Antigravity.Auth`: the case itself reports what its worker
    # would, so the worker only lives until the sign-in ends.
    def methods(_instance), do: {:ok, [%{"id" => "oauth-personal", "name" => "G"}]}
    def login(_instance, _method, _server, _flow), do: Process.sleep(600_000)
    def logout(_instance, _session), do: :ok
    def login_key(_instance), do: nil
  end

  property "a sign-in without its Google link says what it waits for, and only while it does",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)
              if result != :ok, do: IO.puts(HalC2.Prop.report(cmds, history, state, result))
              result == :ok
            after
              HalC2.Prop.stop_services()
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def initial_state, do: %{phase: "idle", started: false, message: nil}

  def command(_state) do
    which = frequency([{4, :current}, {1, :earlier}])

    frequency([
      {4, {:call, __MODULE__, :start, []}},
      {3, {:call, __MODULE__, :tell, [:started, which]}},
      {4, {:call, __MODULE__, :tell, [oneof([:unreached, :not_started]), which]}},
      {2, {:call, __MODULE__, :tell, [:link, which]}},
      {2, {:call, __MODULE__, :tell, [:expire, which]}},
      {1, {:call, __MODULE__, :cancel, []}}
    ])
  end

  # The hint about Google is only timed once the runtime has started.
  def precondition(state, {:call, _, :tell, [:unreached, :current]}),
    do: state.started or not running?(state)

  def precondition(state, {:call, _, :cancel, []}), do: running?(state)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :start, []}) do
    if running?(state),
      do: state,
      else: %{phase: "starting", started: false, message: @starting}
  end

  def next_state(state, _result, {:call, _, :cancel, []}),
    do: %{state | phase: "cancelled", message: @cancelled}

  def next_state(state, _result, {:call, _, :tell, [what, which]}) do
    if which == :current and running?(state), do: told(state, what), else: state
  end

  defp told(state, :started), do: %{state | started: true}
  defp told(state, :link), do: %{state | phase: "waiting", message: @waiting}

  defp told(%{phase: "waiting"} = state, :expire),
    do: %{state | phase: "failed", message: "Google sign-in expired. Start sign-in again."}

  defp told(%{started: true} = state, :expire),
    do: %{state | phase: "failed", message: ~r/could not reach Google/}

  defp told(state, :expire), do: %{state | phase: "failed", message: ~r/did not respond/}

  defp told(%{phase: "starting"} = state, :unreached),
    do: %{state | message: ~r/has not reached Google after 30 seconds/}

  defp told(%{phase: "starting", started: false} = state, :not_started),
    do: %{state | message: ~r/has not started after 90 seconds/}

  defp told(state, _hint), do: state

  defp running?(state), do: state.phase in ["starting", "waiting"]

  def postcondition(state, call, auth) do
    next = next_state(state, nil, call)
    auth["phase"] == next.phase and says?(auth["message"], next.message)
  end

  defp says?(message, %Regex{} = expected), do: message =~ expected
  defp says?(_message, nil), do: true
  defp says?(message, expected), do: message == expected

  # --- commands: each answers the state the server then holds -------------------------

  def start do
    earlier = flow()
    {:ok, _} = ProviderAuth.start(%{"instanceId" => @instance})
    if earlier != flow(), do: Process.put(:earlier, earlier)
    auth()
  end

  def cancel do
    {:ok, _} = ProviderAuth.cancel(%{"instanceId" => @instance, "flowId" => flow()})
    auth()
  end

  # What the worker (`:started`, `:link`) or a timer sends.
  def tell(what, which) do
    id = if which == :current, do: flow(), else: Process.get(:earlier, "none")

    send(
      server(),
      case what do
        :started -> {:auth_started, id}
        :link -> {:auth_interaction, id, %{"type" => "browser", "id" => id, "url" => "u"}, self()}
        :expire -> {:expire, id}
        hint -> {:hint, id, hint}
      end
    )

    auth()
  end

  defp flow, do: auth()["flowId"] || "none"
  defp auth, do: :sys.get_state(server()).auth

  defp server do
    [{pid, _}] = Registry.lookup(HalC2.ProviderAuth.Registry, @instance)
    pid
  end

  defp start_case do
    HalC2.Prop.scratch_home("provider-auth-hint")
    HalC2.Prop.put_env(:provider_auth_module, Stub)

    HalC2.Prop.start_services([
      HalC2.Settings,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.ProviderAuth.Registry},
      {DynamicSupervisor, name: HalC2.ProviderAuth.Supervisor, strategy: :one_for_one}
    ])

    entry = %{"driver" => "antigravity", "enabled" => true}

    {:ok, _} =
      HalC2.Settings.put(
        %{"providerInstances" => %{@instance => entry}},
        elem(HalC2.Settings.get(), 1)
      )

    {:ok, _} = ProviderAuth.subscribe(@instance, self())
    Process.delete(:earlier)
  end
end
