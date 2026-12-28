defmodule HalC2.AcpPermissionsPropTest do
  @moduledoc """
  What an ACP agent's permission request grants, against a model of the turn. Each
  turn the agent asks one permission of some kind with its options in any order (an
  option that bypasses the agent's own checks, as Devin's `plan_bypass` beside
  `plan_accept_edits`, anywhere among them), the user answers it or the access mode
  does, and the agent then asks to create a terminal. Whatever the order:

  - the answer is never a bypass option, whether the user approved or the access
    mode did (upstream #34474);
  - it is an option of the decision's kind when the agent offers one, and a
    cancellation when it does not;
  - what full access approves by itself is the lasting choice when the agent offers one;
  - the user is asked exactly when the access mode is not full access;
  - a terminal is created under full access, after an approved execute in that turn, and
    after one the user approved for the session, and otherwise never: the agent is told
    to ask first (upstream #34526).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @tid "acp-permissions-thread"
  @instance "acpRegistry_permits"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)

  @pool [
    %{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"},
    %{"optionId" => "always", "name" => "Always allow", "kind" => "allow_always"},
    %{"optionId" => "deny", "name" => "Deny", "kind" => "reject_once"},
    %{"optionId" => "never", "name" => "Never", "kind" => "reject_always"},
    %{"optionId" => "plan_bypass", "name" => "Implement and bypass", "kind" => "allow_once"},
    %{
      "optionId" => "plan_accept_edits",
      "name" => "Implement, accept edits",
      "kind" => "allow_once"
    },
    %{"optionId" => "bypassPermissions", "name" => "Bypass always", "kind" => "allow_always"}
  ]

  @refused %{
    "code" => -32603,
    "message" =>
      "The active HAL-C2 runtime policy requires approval for terminal/create. " <>
        "Request permission with session/request_permission before retrying."
  }

  property "an approval never bypasses, and no terminal comes without an approved execute",
    numtests: HalC2.Prop.numtests(40),
    max_size: 10 do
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

  # --- model ----------------------------------------------------------------------

  def initial_state, do: %{sends: 0, access: "full-access", session: false}

  def command(state) do
    frequency([
      {4,
       {:call, __MODULE__, :turn,
        [
          state.sends,
          oneof(["execute", "switch_mode", "edit", "other"]),
          options(),
          oneof(["accept", "acceptForSession", "decline"])
        ]}},
      {1, {:call, __MODULE__, :set_access, [oneof(["full-access", "approval-required"])]}}
    ])
  end

  # Any of the pool, each at most once, in any order.
  defp options, do: let(picks <- list(oneof(@pool)), do: Enum.uniq_by(picks, & &1["optionId"]))

  def precondition(state, {:call, _, :turn, [n | _]}), do: n == state.sends
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :turn, [_, kind, _, decision]}) do
    kept = state.access != "full-access" and kind == "execute" and decision == "acceptForSession"
    %{state | sends: state.sends + 1, session: state.session or kept}
  end

  def next_state(state, _result, {:call, _, :set_access, [mode]}), do: %{state | access: mode}

  def postcondition(state, {:call, _, :turn, [_, kind, options, decision]}, {asked, report}) do
    decision = if state.access == "full-access", do: "acceptForSession", else: decision
    answer = report["answer"]["outcome"]
    chosen = Enum.find(options, &(&1["optionId"] == answer["optionId"]))
    offered = offered(options, decision)

    picked_right =
      case offered do
        [] -> answer == %{"outcome" => "cancelled"}
        _ -> answer["outcome"] == "selected" and chosen in offered
      end

    may_run =
      state.access == "full-access" or state.session or
        (kind == "execute" and decision != "decline")

    picked_right and not (chosen != nil and bypass?(chosen)) and
      asked == (state.access != "full-access") and
      if(may_run, do: created?(report["then_answer"]), else: report["then_answer"] == @refused)
  end

  def postcondition(_state, {:call, _, :set_access, _}, result), do: result == :ok

  defp created?(%{"terminalId" => id}), do: is_binary(id)
  defp created?(_answer), do: false

  # The options that answer the decision: those of the kind it means first, if any is offered.
  defp offered(options, decision) do
    options = Enum.reject(options, &bypass?/1)

    Enum.find_value(kinds(decision), [], fn kind ->
      with [] <- Enum.filter(options, &(&1["kind"] == kind)), do: nil
    end)
  end

  defp kinds("decline"), do: ["reject_once", "reject_always"]
  defp kinds("accept"), do: ["allow_once", "allow_always"]
  defp kinds("acceptForSession"), do: ["allow_always", "allow_once"]

  defp bypass?(option), do: option["optionId"] =~ ~r/bypass/i

  # --- commands -------------------------------------------------------------------

  # One turn: the agent asks a `kind` permission offering `options`, then a terminal.
  # An approval the access mode leaves to the user gets `decision`. Returns whether
  # the user was asked, and the agent's report of both answers.
  def turn(n, kind, options, decision) do
    id = "p#{n}"

    # A title of its own each turn, so no earlier "allow for the session" covers it.
    spec = %{
      "toolCall" => %{"title" => "Step #{n}", "kind" => kind},
      "options" => options,
      "then" => "terminal/create"
    }

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => "permit " <> JSON.encode!(spec),
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"}
      })

    await_turn(id, decision, false)
  end

  def set_access(mode) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "mode-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    :ok
  end

  # Answers the turn's approval with `decision` once it waits on the user, and returns
  # once the turn is over.
  defp await_turn(id, decision, asked) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    run = state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == id))

    pending =
      state |> StreamState.list("runtime-request") |> Enum.find(&(&1["status"] == "pending"))

    cond do
      run && run["status"] in ~w(completed failed) ->
        text =
          state
          |> StreamState.list("message")
          |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run["id"]))
          |> Enum.map_join(&(&1["text"] || ""))

        [_, report] = Regex.run(~r/permit: (\{.*\})/, text)
        {asked, JSON.decode!(report)}

      pending ->
        {:ok, _} =
          Orchestration.dispatch(%{
            "type" => "runtime-request.respond",
            "commandId" => "answer-#{System.unique_integer([:positive])}",
            "threadId" => @tid,
            "requestId" => pending["id"],
            "decision" => decision
          })

        await_turn(id, decision, true)

      true ->
        receive do
          {:hal_c2_stream, @tid, _} -> await_turn(id, decision, asked)
        after
          10_000 -> raise "permission turn did not finish"
        end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("acp-permissions")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    Application.put_env(:hal_c2, :acp_commands, %{
      @instance => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    # A registry instance; the catalog is in memory, so nothing reaches the network.
    HalC2.PersistentTerm.put(
      {HalC2.Acp.Catalog, :index},
      {System.system_time(:millisecond),
       [
         %{
           "id" => "permits-agent",
           "name" => "permits-agent",
           "version" => "1.0.0",
           "distribution" => %{
             "binary" => %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./acme"}}
           }
         }
       ]}
    )

    # Answering a runtime request looks for the thread's session under every provider.
    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providerInstances" => %{
            @instance => %{
              "driver" => "acpRegistry",
              "enabled" => true,
              "config" => %{"agentId" => "permits-agent"}
            }
          }
        },
        version
      )

    HalC2.Acp.drop(@instance)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Permissions",
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    HalC2.Acp.drop(@instance)
    Application.delete_env(:hal_c2, :acp_commands)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
  end
end
