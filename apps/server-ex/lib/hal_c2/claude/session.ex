defmodule HalC2.Claude.Session do
  @moduledoc """
  Owns one `claude` CLI process speaking the stream-json control protocol.

  The session sends `initialize` on start, and passes its reply (which names the
  signed-in account) to the `:handler` as `{:claude, session, {:initialized, reply}}`.
  Transcript messages go to the handler as `{:claude, session, {:message, map}}`. Tool permission prompts arrive as
  `{:claude, session, {:permission, request_id, tool_name, input, context}}` and are
  answered with `answer_permission/3`. A dialog Claude asks the host to show (only the
  kinds named at `initialize`) arrives as `{:claude, session, {:dialog, request_id, kind,
  payload}}` and is answered with `answer_dialog/3`. `control/3` sends any control request
  (`"interrupt"`, `"set_model"`, `"set_permission_mode"`, ...) and waits for its reply.

  With `:mcp` (`%{url, authorization}`) the session hands Claude HAL-C2's MCP server
  over stdin right after `initialize` (`mcp_set_servers`), and holds the user's
  messages until Claude has answered it. A control sent after a held message waits
  behind it, so an interrupt reaches Claude after the message it stops, and is answered
  `:held` at once; questions about the session (`mcp_status`, `get_usage`) are asked
  at once. A server Claude refuses or cannot reach leaves the session without HAL-C2's
  tools; no answer in 90 s ends the session. Those start when Claude answers
  `initialize`: a CLI slow to boot on a busy machine has five minutes of its own for
  that (upstream #30166). What is held goes in the durable
  checkpoint, so an adopted session sends it once Claude answers.

  With `:durable` (a thread id) the CLI outlives the MC: the handler gets
  `{:claude, session, {:checkpoint, checkpoint}}` after each batch to save with its state
  (`HalC2.Subprocess.Durable.save/3`), and `:adopt` starts a session on a CLI an earlier
  MC saved so. No `initialize` is sent then: it already answered one.
  """

  use GenServer

  require Logger

  alias HalC2.Claude.{McpConfig, Protocol}
  alias HalC2.Subprocess

  @mcp_deadline_ms 90_000
  @boot_deadline_ms 300_000
  # The spawner's reports on stderr start with this (`HalC2.Subprocess.Priority`).
  @spawner_prefix "[spawner]"
  # How long a session whose program ended unheard waits for the spawner's line or the
  # program's exit status.
  @spawner_wait_ms 200
  # Controls that ask about the session rather than act on its conversation: never held.
  @questions ["mcp_status", "get_usage"]

  @state_version 1

  # The dialogs the MC can show; Claude sends no other kind. `resume_return` asks
  # whether to compact a long, old conversation before continuing it.
  @dialog_kinds ["resume_return"]

  # The id Claude calls the MC's Stop hook by.
  @stop_hook "hal-c2-stop"

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, hibernate_after: 15_000)

  @spec send_message(GenServer.server(), String.t() | [map], keyword) :: :ok
  def send_message(session, content, opts \\ []),
    do: GenServer.cast(session, {:user_message, content, opts})

  @spec answer_permission(
          GenServer.server(),
          String.t(),
          :allow | {:allow, map} | {:allow_session, [map]} | {:deny, String.t()} | :cancel
        ) :: :ok
  def answer_permission(session, request_id, decision),
    do: GenServer.cast(session, {:answer_permission, request_id, decision})

  @doc "Answers an MCP elicitation with its action and content."
  @spec answer_elicitation(GenServer.server(), String.t(), map) :: :ok
  def answer_elicitation(session, request_id, answer),
    do: GenServer.cast(session, {:answer_elicitation, request_id, answer})

  @doc "Answers a dialog with the user's choice, or `:cancelled` for the dialog's default."
  @spec answer_dialog(GenServer.server(), String.t(), {:completed, term} | :cancelled) :: :ok
  def answer_dialog(session, request_id, result),
    do: GenServer.cast(session, {:answer_dialog, request_id, result})

  @doc """
  Answers Claude's Stop hook (`{:stop_hook, id}`, sent to a handler that asked for it with
  `stop_hook: true`): `:stop` ends the turn there, before Claude's own goal check can
  prompt it again, and `:go_on` leaves it to Claude.
  """
  @spec answer_stop_hook(GenServer.server(), String.t(), :stop | :go_on) :: :ok
  def answer_stop_hook(session, request_id, answer),
    do: GenServer.cast(session, {:answer_stop_hook, request_id, answer})

  @spec control(GenServer.server(), String.t(), map, timeout) ::
          {:ok, map} | :held | {:error, term}
  def control(session, subtype, params \\ %{}, timeout \\ 30_000),
    do: GenServer.call(session, {:control, subtype, params}, timeout)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, sub, mcp_wait} <- subprocess(opts) do
      channel = get_in(opts, [:adopt, :channel]) || %{next_id: 1, permissions: %{}}
      # A CLI an earlier MC left waiting on its servers still owes that answer.
      mcp_wait = mcp_wait or Map.get(channel, :mcp_wait, false)
      # One an earlier MC started before this was kept has answered `initialize`, or
      # gets the shorter wait, as it did.
      booting = mcp_wait and Map.get(channel, :booting, opts[:adopt] == nil)

      # `:boot_deadline` and `:claude_mcp_deadline_ms` (ms) shorten the waits, in tests.
      cond do
        booting ->
          boot_deadline = Keyword.get(opts, :boot_deadline, @boot_deadline_ms)
          Process.send_after(self(), :boot_deadline, boot_deadline)

        mcp_wait ->
          await_mcp()

        true ->
          :ok
      end

      {:ok,
       %{
         v: @state_version,
         sub: sub,
         handler: Keyword.fetch!(opts, :handler),
         next_id: channel.next_id,
         pending: %{},
         offset: get_in(opts, [:adopt, :offset]) || 0,
         # Tool input is echoed back on "allow", so keep it until the prompt is answered.
         permissions: channel.permissions,
         log: Keyword.get(opts, :log),
         # Waiting on Claude's answer to `mcp_set_servers`, with the user messages held
         # until then, oldest first.
         mcp_wait: mcp_wait,
         # Whether Claude has yet to answer `initialize`, while it is waited on.
         booting: booting,
         held: Map.get(channel, :held, []),
         # Whether the program has written anything, the spawner has said it could not
         # exec it, and its exit status (`ended/2`).
         heard: false,
         spawner: false,
         exit: nil
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # Claude's time to answer about its servers, from when it could hear of them.
  defp await_mcp do
    deadline = Application.get_env(:hal_c2, :claude_mcp_deadline_ms, @mcp_deadline_ms)
    Process.send_after(self(), :mcp_deadline, deadline)
  end

  defp subprocess(opts) do
    case opts[:adopt] do
      %{dir: dir, offset: offset} ->
        with {:ok, sub} <- Subprocess.adopt(dir, offset), do: {:ok, sub, false}

      nil ->
        # `:command` replaces the `claude` executable (with its own leading args), e.g. in tests.
        executable = Keyword.get(opts, :command, [Keyword.get(opts, :executable, "claude")])

        with {:ok, sub} <-
               Subprocess.start(
                 executable ++ Protocol.cli_args(opts),
                 [stderr_prefix: @spawner_prefix, stderr_tail: true] ++
                   Keyword.take(opts, [:cd, :env, :cli, :durable, :sandbox, :contain])
               ) do
          HalC2.ProviderLog.options(Keyword.get(opts, :log), opts)

          init =
            Protocol.control_request(
              "init",
              "initialize",
              %{"supportedDialogKinds" => @dialog_kinds}
              |> Map.merge(hooks(opts[:stop_hook]))
              |> Map.merge(title(opts[:title]))
            )

          servers =
            if opts[:mcp] || opts[:mcp_connectors] not in [nil, []],
              do: [
                Protocol.control_request("mcp", "mcp_set_servers", %{
                  "servers" => Protocol.mcp_servers(opts[:mcp], opts[:mcp_connectors] || [])
                })
              ],
              else: []

          case Enum.reduce_while([init | servers], :ok, fn line, :ok ->
                 case Subprocess.write_line(sub, line) do
                   :ok -> {:cont, :ok}
                   error -> {:halt, error}
                 end
               end) do
            :ok ->
              {:ok, sub, servers != []}

            {:error, reason} ->
              # A program the spawner could not exec is gone before it is written to.
              gone = %{sub: sub, heard: false, spawner: false, exit: nil}
              stop = ended(gone, {:shutdown, {:write, reason}})
              stop_program(sub)
              {:error, stop}
          end
        end
    end
  end

  # The hooks Claude asks the MC about, as the Agent SDK's `SDKControlInitializeRequest`
  # and `SDKHookCallbackMatcher` (sdk.d.ts) name them; `timeout` is in seconds.
  defp hooks(true),
    do: %{"hooks" => %{"Stop" => [%{"hookCallbackIds" => [@stop_hook], "timeout" => 30}]}}

  defp hooks(_), do: %{}

  # What Claude lists the session as. Given one, it asks the model for none (upstream #28910).
  defp title(title) when is_binary(title), do: %{"title" => title}
  defp title(_), do: %{}

  @impl true
  def handle_call({:control, subtype, params}, _from, %{held: [_ | _]} = state)
      when subtype not in @questions do
    id = "hal-c2-#{state.next_id}"
    line = Protocol.control_request(id, subtype, params)
    {:reply, :held, checkpoint(%{state | next_id: state.next_id + 1, held: state.held ++ [line]})}
  end

  def handle_call({:control, subtype, params}, from, state) do
    id = "hal-c2-#{state.next_id}"
    write!(state, Protocol.control_request(id, subtype, params))

    {:noreply,
     checkpoint(%{state | next_id: state.next_id + 1, pending: Map.put(state.pending, id, from)})}
  end

  @impl true
  def handle_cast({:user_message, content}, state),
    do: handle_cast({:user_message, content, []}, state)

  # Saved at once, as a message written is: lost, the restored turn would never end.
  def handle_cast({:user_message, content, opts}, %{mcp_wait: true} = state),
    do:
      {:noreply,
       checkpoint(%{state | held: state.held ++ [Protocol.user_message(content, opts)]})}

  def handle_cast({:user_message, content, opts}, state) do
    write!(state, Protocol.user_message(content, opts))
    {:noreply, checkpoint(state)}
  end

  def handle_cast({:answer_permission, id, decision}, state) do
    case Map.pop(state.permissions, id) do
      {nil, _} ->
        {:noreply, state}

      {input, permissions} ->
        write!(state, Protocol.permission_reply(id, decision, input))
        {:noreply, checkpoint(%{state | permissions: permissions})}
    end
  end

  def handle_cast({:answer_elicitation, id, answer}, state) do
    write!(state, Protocol.elicitation_reply(id, answer))
    {:noreply, checkpoint(state)}
  end

  def handle_cast({:answer_dialog, id, result}, state) do
    write!(state, Protocol.dialog_reply(id, result))
    {:noreply, checkpoint(state)}
  end

  def handle_cast({:answer_stop_hook, id, answer}, state) do
    reply = if answer == :stop, do: %{"continue" => false}, else: %{}
    write!(state, Protocol.control_success(id, reply))
    {:noreply, checkpoint(state)}
  end

  @impl true
  def handle_info({:subprocess_lines, _reader, lines}, state) do
    state = Enum.reduce(lines, state, &handle_line/2)
    Subprocess.ack(state.sub)
    {:noreply, %{state | heard: true}}
  end

  # The spawner's own report that the program could not be exec'd, the only stderr
  # this session keeps (`:stderr_prefix`).
  def handle_info({:subprocess_stderr, _reader, lines}, state),
    do: {:noreply, %{state | spawner: state.spawner or spawner?(lines)}}

  def handle_info({:subprocess_offset, _reader, offset}, state),
    do: {:noreply, checkpoint(%{state | offset: offset}, false)}

  def handle_info(:mcp_deadline, %{mcp_wait: true} = state),
    do: {:stop, {:shutdown, :mcp_servers_unanswered}, state}

  def handle_info(:boot_deadline, %{mcp_wait: true, booting: true} = state),
    do: {:stop, {:shutdown, :mcp_servers_unanswered}, state}

  def handle_info({:subprocess_eof, _reader}, state), do: {:stop, ended(state, :eof), state}

  # A program the MC keeps learns of a write it could not take only afterwards.
  def handle_info({:subprocess_write_failed, _reader, reason}, state),
    do: {:stop, ended(state, {:shutdown, {:write, reason}}), state}

  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # The program's own exit, which ends what it left in its scope; the end of its output
  # still ends the session.
  def handle_info(other, state) do
    case Subprocess.exit_status(state.sub, other) do
      {:ok, status} -> {:noreply, %{state | exit: status}}
      :error -> {:noreply, state}
    end
  end

  # How a session whose program is gone (its output ended, `:eof`, or it could not be
  # written to) stops, for the turn to say (`HalC2.ProviderEnding`):
  # `{:shutdown, :cannot_start}` for a program that said nothing and that the spawner
  # could not exec (its line on stderr, exit 125); `{:shutdown, :oom_killed}` for one an
  # out-of-memory kill in its scope ended (`Subprocess.oom_killed?/1`);
  # `{:shutdown, {:exited, status, stderr}}` for any other, with the last lines of its
  # stderr when it said nothing else (its only account of why) and a nil status when it
  # left none, as when the scope it was to run in could not start; but `otherwise` for
  # one that could not be written to and left neither. The spawner's line and the exit
  # status come from other processes than the output, so either may still be on its way:
  # the exit status always comes, for a program this MC started.
  defp ended(state, otherwise) do
    deadline = System.monotonic_time(:millisecond) + @spawner_wait_ms

    ending = await_end(%{state | spawner: state.spawner and not state.heard}, deadline)
    # A clean exit is never an out-of-memory kill: only ask systemd about the others.
    oom_killed = elem(ending, 1) != 0 and Subprocess.oom_killed?(state.sub)

    said = if state.heard, do: "", else: stderr(state)

    case {state.heard, ending} do
      {false, {spawner, status}} when spawner or status == 125 ->
        {:shutdown, :cannot_start}

      # Whatever status came: a program the MC keeps may have none once its scope is gone.
      {_, {_, status}} when oom_killed and status != 0 ->
        {:shutdown, :oom_killed}

      {_, {_, nil}} when otherwise != :eof and said == "" ->
        otherwise

      {_, {_, status}} ->
        {:shutdown, {:exited, status, said}}
    end
  end

  # `{spawner, status}`: whether the spawner said it could not exec the program, and the
  # program's exit status, or nil when it has none by `deadline`.
  defp await_end(%{spawner: true} = state, _deadline), do: {true, state.exit}
  defp await_end(%{exit: status}, _deadline) when is_integer(status), do: {false, status}

  # A program the MC keeps reported its status before the end of its output, unless it
  # closed its stdout first. Only one that said nothing can be one the spawner could not
  # exec.
  defp await_end(%{sub: %Subprocess{durable: %{}}} = state, deadline) do
    case Subprocess.exited(state.sub, remaining(deadline)) do
      {:ok, status} -> {false, status}
      _ when state.heard -> {false, nil}
      _ -> await_spawner(state, deadline)
    end
  end

  defp await_end(state, deadline) do
    ref = exit_ref(state.sub)

    receive do
      {:subprocess_stderr, _reader, lines} ->
        await_end(%{state | spawner: not state.heard and spawner?(lines)}, deadline)

      {^ref, {:ok, status}} = exited ->
        _ = Subprocess.exit_status(state.sub, exited)
        # Back in the mailbox for `Subprocess.stop/1`, which waits on it.
        send(self(), exited)
        {false, status}
    after
      remaining(deadline) -> {false, nil}
    end
  end

  defp await_spawner(state, deadline) do
    receive do
      {:subprocess_stderr, _reader, lines} ->
        if spawner?(lines), do: {true, nil}, else: await_spawner(state, deadline)
    after
      remaining(deadline) -> {false, nil}
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The last lines the program wrote to stderr, which only a program that said nothing
  # is asked for: the account of why it ended, at the chance of a secret in it.
  defp stderr(state), do: Subprocess.stderr_tail(state.sub, 500)

  defp spawner?(lines), do: Enum.any?(lines, &(&1 =~ "execvp(): failed"))

  defp exit_ref(%{durable: nil, proc: %{exit_ref: ref}}), do: ref
  defp exit_ref(_sub), do: make_ref()

  # A write to a program that is gone ends the session as the end of its output does
  # (`ended/2`), from wherever in a callback it was made.
  defp write!(state, line) do
    case Subprocess.write_line(state.sub, line) do
      :ok -> :ok
      {:error, reason} -> throw({:stop, ended(state, {:shutdown, {:write, reason}}), state})
    end
  end

  @impl true
  def terminate(_reason, state) do
    for {_id, from} <- state.pending, do: GenServer.reply(from, {:error, :closed})

    try do
      stop_program(state.sub)
    after
      cleanup_config(state)
    end
  end

  # A program slow to report its exit (one whose core is being dumped) must not turn
  # how the session ended into a timeout: Exile's process ends it with this one.
  defp stop_program(sub) do
    Subprocess.stop(sub)
  catch
    :exit, _ -> :ok
  end

  # A session from an MC that still wrote Claude's MCP config to a file
  # (`HalC2.Claude.McpConfig`); durable ones go with their durable directory.
  defp cleanup_config(%{sub: %{durable: nil}} = state),
    do: McpConfig.remove(Map.get(state, :mcp_config_dir))

  defp cleanup_config(_state), do: :ok

  @impl true
  def code_change(_old_vsn, state, _extra),
    do:
      {:ok,
       state
       |> Map.put_new(:offset, 0)
       |> Map.put_new(:mcp_wait, false)
       |> Map.put_new(:booting, false)
       |> Map.put_new(:held, [])
       |> Map.put_new(:heard, false)
       |> Map.put_new(:spawner, false)
       |> Map.put_new(:exit, nil)
       |> Map.put(:v, @state_version)}

  # After what the CLI wrote and after what it was sent.
  defp checkpoint(state, wrote \\ true)

  defp checkpoint(%{sub: %{durable: %{dir: dir}}} = state, wrote) do
    notify(
      state,
      {:checkpoint,
       %{
         dir: dir,
         wrote: wrote,
         offset: state.offset,
         channel: %{
           next_id: state.next_id,
           permissions: state.permissions,
           mcp_wait: state.mcp_wait,
           booting: Map.get(state, :booting, false),
           held: state.held
         }
       }}
    )

    state
  end

  defp checkpoint(state, _wrote), do: state

  defp handle_line(line, state) do
    HalC2.ProviderLog.native(Map.get(state, :log), line)

    case Protocol.decode(line) do
      {:control_response, "init", reply} ->
        notify(state, {:initialized, reply})
        booted(state)

      {:control_response, "mcp", reply} ->
        mcp_answered(state, reply)

      {:control_response, id, reply} ->
        {from, pending} = Map.pop(state.pending, id)
        if from, do: GenServer.reply(from, reply)
        %{state | pending: pending}

      {:permission, id, tool, input, context} ->
        notify(state, {:permission, id, tool, input, context})
        %{state | permissions: Map.put(state.permissions, id, input)}

      {:control_cancel, id} ->
        notify(state, {:permission_cancelled, id})
        %{state | permissions: Map.delete(state.permissions, id)}

      {:control_request, id, %{"subtype" => "request_user_dialog", "dialog_kind" => kind} = r}
      when kind in @dialog_kinds ->
        notify(state, {:dialog, id, kind, r["payload"] || %{}})
        state

      {:control_request, id, %{"subtype" => "elicitation"} = request} ->
        notify(state, {:elicitation, id, request})
        state

      {:control_request, id, %{"subtype" => "hook_callback", "callback_id" => @stop_hook}} ->
        notify(state, {:stop_hook, id})
        state

      {:control_request, id, request} ->
        # Other hooks and MCP-over-control are not wired; refuse rather than hang the turn.
        Subprocess.write_line(
          state.sub,
          JSON.encode_to_iodata!(%{
            "type" => "control_response",
            "response" => %{
              "subtype" => "error",
              "request_id" => id,
              "error" => "unsupported: #{request["subtype"]}"
            }
          })
        )

        state

      {:message, message} ->
        notify(state, {:message, message})
        state

      {:invalid, _} ->
        state
    end
  end

  # Claude reads what it was sent only once it has booted, so its time to answer about
  # its servers starts here.
  defp booted(%{booting: true, mcp_wait: true} = state) do
    await_mcp()
    %{state | booting: false}
  end

  defp booted(%{booting: true} = state), do: %{state | booting: false}
  defp booted(state), do: state

  # Claude has HAL-C2's server, or runs without it: the held messages go in now.
  # Only server names are logged, as an error's text can echo the header.
  defp mcp_answered(state, reply) do
    refused =
      case reply do
        {:ok, %{"errors" => %{} = errors}} -> Map.keys(errors)
        {:ok, _} -> []
        {:error, _} -> ["hal-c2"]
      end

    if refused != [],
      do:
        Logger.warning("Claude runs without MCP servers it refused: #{Enum.join(refused, ", ")}")

    for line <- state.held, do: write!(state, line)
    checkpoint(%{state | mcp_wait: false, held: []})
  end

  defp notify(state, event), do: send(state.handler, {:claude, self(), event})
end
