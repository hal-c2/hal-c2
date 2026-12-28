defmodule HalC2.JsonRpc.Connection do
  @moduledoc """
  Owns one JSON-RPC subprocess (a Codex app-server or an ACP agent).

  Callers use `call/4`, `request/5` and `notify/3`. Incoming notifications and server-to-client
  requests go to the `:handler` pid as `{:json_rpc, conn, message}`; the handler
  answers requests with `respond/3`. If the subprocess exits, pending calls fail with
  `{:error, :closed}` and the connection stops (a call written once the subprocess has
  closed its stdin fails so too, and `stop/1` of a stopped one is a no-op); with `:program` (the subprocess's
  name, as its user knows it) they fail with the exit instead, in the words that
  program's own client used (`"Codex App Server process exited with code 1"`, its code as
  `"exitCode"`), and the connection stops with that error as its reason,
  `{:shutdown, {:ended, error}}`, for a call that comes too late (`gone/2`). With `:log` (`t:HalC2.ProviderLog.log/0`), every
  line the subprocess sends also goes to `HalC2.ProviderLog`. With `:stderr_prefix`,
  stderr lines starting with it reach the handler as `{:invalid, line}`, like a
  non-JSON stdout line, and are not logged; the rest of stderr is discarded. With
  `:stderr_tail` and `:program`, an exit also carries the last lines of stderr, as
  `"stderr"` beside the message: why a program that died on start died; `:whole`
  keeps every line of its last 4,096 bytes. With `:eof_grace` (ms) and `:program`, a
  program whose output ends and that has not exited that long after is not waited
  on: calls fail at once with `"<program> input stream ended."` (upstream #21323),
  and the stop that follows ends it. With `:max_message` (bytes) and `:program`, a longer
  message ends the connection too, its calls failing with `"<program> sent a message too
  large to read"`; without it, a line longer than `HalC2.Subprocess` takes is dropped.
  With `:strict` and `:program`, a line that is not JSON ends the connection too: the
  handler still gets it as `{:invalid, line}`, and the calls fail with `"<program>
  protocol operation 'decode-wire-message' failed."` rather than wait on an answer that
  may have been that line.

  A call that certainly never reached a `:program` that ended fails with the exit marked
  `"unsent" => true` too, and may be made again on another connection: no part of the
  program can have acted on it. Everything else a call fails with, an exit without the
  mark above all, leaves open whether the program took it. What proves it is that the
  line's last byte, the newline that makes it a message, never got in: the write of it
  failed (`{:unwritten, id}`), or the helper of a program the MC keeps could not pass it on
  (`Subprocess.undelivered?/1`). A line that got in before the program died, read or not,
  proves nothing.

  With `:durable` (a thread id) the subprocess outlives the MC. After each batch of
  output the handler then gets `{:json_rpc, conn, {:checkpoint, checkpoint}}` to save
  with its state (`HalC2.Subprocess.Durable.save/3`), and `:adopt` starts a connection
  on a program an earlier MC saved so. A call that was out when that MC went has no
  caller any more: its reply reaches the handler as
  `{:json_rpc, conn, {:response_after_restart, method, reply}}`. A caller that has to
  know which call that was sends its method as `{method, tag}` (to `call/4`,
  `request/5` or `ask/4`): the wire carries `method`, and the reply after a restart
  names `{method, tag}`. A request the subprocess made and the handler had not answered
  is still open: `unanswered/1` of the snapshot's channel names those.

  With `:generations` the subprocess is an ACP agent of either protocol generation, which
  its callers need not know (`HalC2.Acp.Generation`): a call the agent's generation has no
  method for fails without being sent. An adopted program goes on in the generation of
  its checkpoint.

  The state is versioned so a hot upgrade can migrate it in `code_change/3`.
  """

  use GenServer

  require Logger

  alias HalC2.Acp.Generation
  alias HalC2.{JsonRpc, Subprocess}
  alias HalC2.Orchestration.UserFacingErrors

  @state_version 1
  # How long a program's exit has to arrive once its output ended or a write to it
  # failed, before its calls fail without it.
  @grace_ms 250
  # The largest request id: some agents read an id as a signed 32-bit number.
  @max_id 2_147_483_647

  @typedoc "A call's method, or `{method, tag}` (see above)."
  @type method :: String.t() | {String.t(), term}

  @type option ::
          {:cmd, [String.t()]}
          | {:handler, pid}
          | {:dialect, JsonRpc.dialect()}
          | {:cd, String.t()}
          | {:env, [{String.t(), String.t()}]}
          | {:cli, HalC2.ProviderCli.start() | nil}
          | {:log, HalC2.ProviderLog.log()}
          | {:stderr_prefix, String.t() | nil}
          | {:stderr_tail, boolean | :whole}
          | {:eof_grace, non_neg_integer | nil}
          | {:max_message, pos_integer | nil}
          | {:strict, boolean}
          | {:generations, boolean}
          | {:program, String.t() | nil}
          | {:durable, String.t() | nil}
          | {:adopt, %{dir: String.t(), offset: non_neg_integer, channel: map}}

  @spec start_link([option]) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, hibernate_after: 15_000)

  @spec call(GenServer.server(), method, term, timeout) :: {:ok, term} | {:error, term}
  # A tail call, so a caller waiting on a reply (for minutes, in a turn) runs no
  # `Connection` code meanwhile: a `try` here kept every caller on the old version
  # across an upgrade, and the next one killed them. A call that reaches a
  # connection already stopped exits (`:noproc`); `HalC2.Acp` treats that as closed.
  def call(conn, method, params, timeout \\ call_wait()),
    do: GenServer.call(conn, {:call, method, params}, timeout)

  # How long a request waits for its answer; a turn's prompt is sent with `request/5`,
  # which waits as long as the turn takes.
  defp call_wait, do: Application.get_env(:hal_c2, :json_rpc_call_ms, 30_000)

  @doc """
  What a `call/4` that exited because the connection was gone failed with, for the
  owner that started it linked and traps exits: the error its open calls failed with
  as it stopped, `{:error, :closed}` when it stopped with none. A program that dies as
  it starts stops its connection before the first call reaches it, and that call
  exits (`:noproc`), with the exit and what the program printed only in the
  connection's exit reason (`{:shutdown, {:ended, error}}`). The `{:EXIT, conn, _}`
  is read for it and goes back to the mailbox. Any other exit (a timeout) exits again.

  Such a call was never handled: the connection answers every call it took up before it
  stops. So the program was certainly not sent it, whatever the error says.
  """
  @spec gone(pid, term) :: {:error, term}
  def gone(conn, {reason, {GenServer, :call, _}} = exit) do
    case reason do
      # It stopped while the call waited in its mailbox: the call exits with its reason.
      {:shutdown, {kind, error}} when kind in [:ended, :write_failed] ->
        {:error, error}

      reason when reason in [:noproc, :normal] ->
        receive do
          {:EXIT, ^conn, why} = message ->
            send(self(), message)

            case why do
              {:shutdown, {kind, error}} when kind in [:ended, :write_failed] -> {:error, error}
              _ -> {:error, :closed}
            end
        after
          # The link's exit is on its way, if not already here: this bounds an owner
          # that broke the contract (not linked, or not trapping), never a wait for it.
          1_000 -> {:error, :closed}
        end

      _ ->
        exit(exit)
    end
  end

  def gone(_conn, exit), do: exit(exit)

  @doc """
  Runs `fun`, which starts connections with a `:program` and closes them with `close/1`,
  with exits trapped: such a connection stops with its program's failure, which would
  take a caller that does not trap exits with it.
  """
  @spec trapping((-> result)) :: result when result: term
  def trapping(fun) do
    trap = Process.flag(:trap_exit, true)

    try do
      fun.()
    after
      Process.flag(:trap_exit, trap)

      # A caller that did not trap exits stops on a linked process's failure, as it
      # would have.
      with false <- trap, {:failed, reason} <- HalC2.Exits.untrapped(), do: exit(reason)
    end
  end

  @doc "Stops a connection the caller started and traps the exit of, and takes that exit."
  @spec close(pid) :: :ok
  def close(conn) do
    stop(conn)

    receive do
      {:EXIT, ^conn, _reason} -> :ok
    after
      # Once its link has delivered it; a caller that took it already waits no longer.
      1_000 -> :ok
    end
  end

  @doc """
  Sends a call without waiting for its reply, adding it to `reqids` under `label`.
  The reply reaches the caller as a message; take it out with
  `:gen_server.check_response/3`. A caller that is also the connection's `:handler`
  gets it after every notification the subprocess sent before it (both come from this
  process); any other caller has no such order.
  """
  @spec request(GenServer.server(), method, term, term, :gen_server.request_id_collection()) ::
          :gen_server.request_id_collection()
  def request(conn, method, params, label, reqids),
    do: :gen_server.send_request(conn, {:call, method, params}, label, reqids)

  @doc """
  Sends a call whose reply reaches the `:handler` as `{:json_rpc, conn, {:reply, tag, reply}}`,
  in the one stream of messages its notifications come in: after every notification the
  subprocess sent before the reply, and before any it sent after. A connection that
  closes first replies as `call/4` would.
  """
  @spec ask(GenServer.server(), method, term, term) :: :ok
  def ask(conn, method, params, tag), do: GenServer.cast(conn, {:ask, method, params, tag})

  @spec notify(GenServer.server(), String.t(), term) :: :ok
  def notify(conn, method, params), do: GenServer.cast(conn, {:notify, method, params})

  @doc """
  Writes a notification and says whether it reached the subprocess's stdin: `notify/3`
  for a message the caller must not lose (an answer it would otherwise drop).
  """
  @spec deliver(GenServer.server(), String.t(), term) :: :ok | {:error, term}
  def deliver(conn, method, params) do
    GenServer.call(conn, {:deliver, method, params})
  catch
    :exit, _ -> {:error, :closed}
  end

  @spec respond(GenServer.server(), JsonRpc.id(), {:ok, term} | {:error, map}) :: :ok
  def respond(conn, id, reply), do: GenServer.cast(conn, {:respond, id, reply})

  @doc """
  The requests a saved program made that had no answer when its MC went, id to method,
  from its checkpoint's `channel` (none in one saved before they were kept).
  """
  @spec unanswered(map) :: %{JsonRpc.id() => String.t()}
  def unanswered(channel), do: Map.get(channel, :asked, %{})

  @spec os_pid(GenServer.server()) :: pos_integer | nil
  def os_pid(conn), do: GenServer.call(conn, :os_pid)

  # A connection whose program already exited has stopped on its own.
  @spec stop(GenServer.server()) :: :ok
  def stop(conn) do
    GenServer.stop(conn)
  catch
    :exit, _ -> :ok
  end

  @doc "What the calls of a `:strict` connection to `program` fail with after a line that is not JSON."
  @spec undecoded(String.t()) :: String.t()
  def undecoded(program), do: "#{program} protocol operation 'decode-wire-message' failed."

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    adopt = opts[:adopt]

    case subprocess(opts) do
      {:ok, sub} ->
        {:ok,
         %{
           v: @state_version,
           sub: sub,
           handler: Keyword.fetch!(opts, :handler),
           dialect: Keyword.get(opts, :dialect, :bare),
           next_id: if(adopt, do: adopt.channel.next_id, else: 1),
           pending: %{},
           methods: %{},
           offset: if(adopt, do: adopt.offset, else: 0),
           earlier: if(adopt, do: adopt.channel.methods, else: %{}),
           # The subprocess's own requests that wait for `respond/3`, id to method.
           asked: if(adopt, do: unanswered(adopt.channel), else: %{}),
           log: Keyword.get(opts, :log),
           log_tools: %{},
           program: Keyword.get(opts, :program),
           stderr_tail: Keyword.get(opts, :stderr_tail, false),
           eof_grace: Keyword.get(opts, :eof_grace),
           strict: Keyword.get(opts, :strict, false),
           generation:
             if(adopt,
               do: Map.get(adopt.channel, :generation),
               else: if(opts[:generations], do: Generation.new())
             ),
           input_ended: false,
           exit_status: nil,
           oom: false,
           stderr: "",
           stderr_label: Keyword.get(opts, :stderr_label),
           stderr_written: nil,
           stop_ms: Keyword.get(opts, :stop_ms, 2_000),
           broken: nil,
           last_sent: nil,
           undelivered: false
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp subprocess(opts) do
    case opts[:adopt] do
      %{dir: dir, offset: offset} ->
        Subprocess.adopt(dir, offset, opts[:stderr_prefix], opts[:max_message])

      nil ->
        cmd = Keyword.fetch!(opts, :cmd)

        taken = [:cd, :env, :cli, :stderr_prefix, :stderr_tail, :durable, :sandbox, :contain]

        Subprocess.start(
          cmd,
          opts |> Keyword.take(taken) |> Keyword.put(:max_line, opts[:max_message])
        )
    end
  end

  @impl true
  # A connection that has stopped writing answers at once, in the words it failed in.
  def handle_call({:call, _method, _params}, _from, %{broken: error} = state)
      when error != nil,
      do: {:reply, {:error, error}, state}

  def handle_call({:call, method, params}, from, state) do
    id = free_id(state.next_id, state)

    case translated(state.generation, id, method_name(method), params) do
      {:ok, name, params, generation} ->
        line = JsonRpc.request(state.dialect, id, name, params)
        write_call(line, id, method, from, state, generation)

      {:error, refusal} ->
        {:reply, {:error, refusal}, state}
    end
  end

  def handle_call({:deliver, method, params}, _from, state) do
    reply = Subprocess.write_line(state.sub, JsonRpc.notification(state.dialect, method, params))
    {:reply, reply, state |> Map.put(:last_sent, nil) |> checkpoint()}
  end

  def handle_call(:os_pid, _from, state), do: {:reply, Subprocess.os_pid(state.sub), state}

  defp translated(nil, _id, method, params), do: {:ok, method, params, nil}

  defp translated(generation, id, method, params),
    do: Generation.call(generation, id, method, params)

  defp write_call(line, id, method, from, state, generation) do
    case Subprocess.write_line(state.sub, line) do
      :ok ->
        {:noreply,
         %{
           state
           | next_id: id + 1,
             pending: Map.put(state.pending, id, from),
             methods: Map.put(state.methods, id, method),
             generation: generation
         }
         |> Map.put(:last_sent, id)
         |> checkpoint()}

      # The agent closed its stdin, dying or about to, before this call reached it:
      # the call has met a closed connection, as one sent after the close does.
      {:error, reason} when state.program == nil and reason in [:epipe, :closed] ->
        {:reply, {:error, :closed}, state}

      {:error, reason} when state.program == nil ->
        {:reply, {:error, reason}, state}

      {:error, reason} ->
        state = write_failed(reason, state)
        {:noreply, %{state | pending: Map.put(state.pending, {:unwritten, id}, from)}}
    end
  end

  @impl true
  # A call whose reply goes to the handler as a message. Ahead of the broken guard: on
  # a broken connection it is answered with the write error, as a call is.
  def handle_cast({:ask, method, params, tag}, state) do
    case handle_call({:call, method, params}, {:handler, tag}, state) do
      {:noreply, state} ->
        {:noreply, state}

      {:reply, reply, state} ->
        send(state.handler, {:json_rpc, self(), {:reply, tag, reply}})
        {:noreply, state}
    end
  end

  def handle_cast(_message, %{broken: error} = state) when error != nil, do: {:noreply, state}

  def handle_cast({:notify, method, params}, state),
    do: cast_line(JsonRpc.notification(state.dialect, method, params), state)

  def handle_cast({:respond, id, reply}, state) do
    state = %{state | asked: Map.delete(state.asked, id)}
    cast_line(JsonRpc.response(state.dialect, id, reply), state)
  end

  defp cast_line(line, state) do
    case Subprocess.write_line(state.sub, line) do
      {:error, reason} when state.program != nil -> {:noreply, write_failed(reason, state)}
      _ -> {:noreply, state |> Map.put(:last_sent, nil) |> checkpoint()}
    end
  end

  # A program that stopped reading its input while its output stays open would leave
  # every call waiting on an answer to a request it never read (upstream #27924). A
  # `:program` connection whose write fails takes no more: what is sent from then on
  # fails at once with the write error. A program that is dying closes its stdin
  # too, so its exit gets `@grace_ms` to arrive first and be the error, with what it
  # printed (`{:subprocess_eof, _}`); otherwise the open calls fail with the write
  # error and the owner gets it as the exit reason, `{:shutdown, {:write_failed, error}}`.
  # A program the MC keeps sends no end of output after a failed write (its reader has
  # gone with the helper), so its exit is waited on at once instead (`broke/1`).
  # Marked `"ended"` like an exit: the program can take nothing more, so its owner drops it.
  defp write_failed(reason, state) do
    error = %{
      "message" => "#{state.program} stopped taking input (write failed: #{reason})",
      "ended" => true
    }

    Process.send_after(self(), :write_failed, @grace_ms)
    %{state | broken: error}
  end

  # Ids start over after the largest one, past those a call still waits on.
  defp free_id(id, state) when id > @max_id, do: free_id(1, state)

  defp free_id(id, state) do
    if is_map_key(state.pending, id) or is_map_key(state.earlier, id),
      do: free_id(id + 1, state),
      else: id
  end

  defp durable?(%{sub: %Subprocess{durable: %{}}}), do: true
  defp durable?(_state), do: false

  @impl true
  def handle_info({:subprocess_lines, _reader, lines}, state) do
    state = Enum.reduce(lines, state, &handle_line/2)
    Subprocess.ack(state.sub)
    {:noreply, state}
  end

  def handle_info({:subprocess_offset, _reader, offset}, state),
    do: {:noreply, checkpoint(%{state | offset: offset}, false)}

  def handle_info({:subprocess_stderr, _reader, lines}, state) do
    for line <- lines, do: send(state.handler, {:json_rpc, self(), {:invalid, line}})
    {:noreply, state}
  end

  def handle_info({:subprocess_eof, _reader}, state) do
    # The exit status is read here, while the subprocess can still be asked, so a
    # call left open fails with the exit rather than a bare close.
    if state.program do
      state = ended(state, grace(state))

      case end_error(state) do
        :closed -> {:stop, :normal, state}
        error -> {:stop, {:shutdown, {:ended, error}}, state}
      end
    else
      {:stop, :normal, state}
    end
  catch
    :exit, _ -> {:stop, :normal, state}
  end

  # The calls fail with it as the connection stops (`end_error/1`): the program's answer to
  # one of them may be what could not be read.
  def handle_info({:subprocess_too_long, _reader}, state) do
    error = %{
      "message" => "#{state.program} sent a message too large to read",
      "tooLarge" => true,
      "ended" => true
    }

    {:stop, {:shutdown, {:ended, error}}, %{state | broken: error}}
  end

  # A program the MC keeps learns of a write it could not take only afterwards, from a
  # reader that ends with it: its exit is the next message, so this one decides.
  def handle_info({:subprocess_write_failed, _reader, reason}, state) do
    cond do
      state.broken -> broke(state)
      state.program -> broke(write_failed(reason, state))
      true -> {:stop, :normal, state}
    end
  end

  def handle_info(:write_failed, state), do: broke(state)

  def handle_info({:invalid_line, line}, state) do
    send(state.handler, {:json_rpc, self(), {:invalid, line}})

    if state.strict and state.program != nil do
      error = %{"message" => undecoded(state.program), "ended" => true}
      {:stop, {:shutdown, {:ended, error}}, %{state | broken: error}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # The program's exit can arrive before its output ends; kept for the eof above.
  def handle_info(other, state) do
    case Subprocess.exit_status(state.sub, other) do
      {:ok, status} -> {:noreply, %{state | exit_status: status}}
      :error -> {:noreply, state}
    end
  end

  # hal-c2#3367: a program the MC keeps that died at the failed write reports its
  # status, which ends its calls as its end of output would have: with the exit, what
  # it printed, or the out-of-memory kill. One still running with its stdin closed has
  # not ended by the time an owned program's end would have come, and fails with the
  # write error, as an owned one whose end has not come does.
  defp broke(%{broken: error} = state) do
    case durable?(state) && Subprocess.exited(state.sub, @grace_ms) do
      {:ok, status} -> stop_ended(ended(state, status), error)
      :unknown -> stop_ended(ended(state, nil), error)
      _owned_or_running -> {:stop, {:shutdown, {:write_failed, error}}, state}
    end
  catch
    :exit, _ -> {:stop, {:shutdown, {:write_failed, error}}, state}
  end

  # Fails the calls with the program's end, or with the write error where the end
  # names nothing more.
  defp stop_ended(state, write_error) do
    case end_error(state) do
      ^write_error -> {:stop, {:shutdown, {:write_failed, write_error}}, state}
      error -> {:stop, {:shutdown, {:ended, error}}, state}
    end
  end

  # Whether a program whose output ended is still running `:eof_grace` later.
  defp grace(%{eof_grace: grace, exit_status: nil} = state) when is_integer(grace) do
    case Subprocess.exited(state.sub, grace) do
      {:ok, status} -> status
      :running -> :running
      :unknown -> nil
    end
  end

  defp grace(state), do: state.exit_status

  defp ended(state, :running), do: %{state | input_ended: true}

  defp ended(state, status) do
    # Before the stop, whose wait forgets the scope's out-of-memory kill. A clean exit
    # is never one, so systemd is asked only about the others.
    oom = status != 0 and Subprocess.oom_killed?(state.sub)

    # Before the stop too, which ends the helper that knows.
    undelivered =
      is_map_key(state.pending, Map.get(state, :last_sent)) and
        Subprocess.undelivered?(state.sub)

    # Before the tail, whose reader is done once it has handed that over.
    written =
      if Map.get(state, :stderr_label),
        do: kept_stderr(state) || Subprocess.stderr_written(state.sub)

    stderr =
      case state.stderr_tail do
        :whole -> Subprocess.stderr_tail(state.sub, 1_000, :all)
        true -> Subprocess.stderr_tail(state.sub)
        _ -> ""
      end

    status =
      case status || Subprocess.stop(state.sub, 1_000) do
        {:ok, status} -> status
        status when is_integer(status) -> status
        _ -> nil
      end

    Map.merge(state, %{
      exit_status: status,
      stderr: stderr,
      stderr_written: written,
      oom: oom,
      undelivered: undelivered
    })
  end

  # The calls still waiting fail with `:closed`, or with an error the program's end
  # names, marked `"ended" => true`: an error reply of the program's own never is.
  @impl true
  def terminate(_reason, state) do
    error = end_error(state)
    for {id, from} <- state.pending, do: reply(state, from, {:error, unsent(error, id, state)})
    written = Map.get(state, :stderr_written) || kept_stderr(state)

    # The subprocess may already be gone (its exit is why this connection stops).
    try do
      Subprocess.stop(state.sub, Map.get(state, :stop_ms, 2_000))
    catch
      :exit, _ -> :ok
    end

    log_stderr(state, written)
  end

  # Tells what a program the MC keeps wrote, once it is stopped. Its stop removes the file
  # that went to, and a program may write as it stops, so the file is opened before.
  defp kept_stderr(state) do
    if Map.get(state, :stderr_label) && durable?(state),
      do: Subprocess.Durable.stderr_counter(state.sub.durable.dir)
  end

  # How much the program wrote to stderr, and none of it.
  defp log_stderr(state, written) do
    if label = Map.get(state, :stderr_label) do
      written =
        if is_function(written),
          do: written.(),
          else: written || Subprocess.stderr_written(state.sub)

      if written > 0, do: Logger.info("#{label}: wrote #{written} bytes to its error output")
    end
  end

  # The error the call `id` fails with, marked when the program, which has ended, never got
  # it. One that only stopped reading is not marked: it may run on.
  defp unsent(%{"exitCode" => _} = error, id, state),
    do: if(unsent?(id, state), do: Map.put(error, "unsent", true), else: error)

  defp unsent(error, _id, _state), do: error

  # What a sandboxed program's stream says of a write is no such proof.
  defp unsent?({:unwritten, _id}, %{sub: %Subprocess{proc: %Exile.Process{}}}), do: true
  defp unsent?(id, state), do: Map.get(state, :undelivered, false) and id == state.last_sent

  defp end_error(state) do
    case {state.program, state.exit_status} do
      {program, _} when is_binary(program) and state.input_ended ->
        %{"message" => "#{program} input stream ended.", "ended" => true}

      # The kernel ended the program's scope for using too much memory.
      # Whatever status came: a program the MC keeps may have none once its scope is gone.
      {program, status} when is_binary(program) and state.oom ->
        %{
          "message" => UserFacingErrors.turn_failure(:oom_killed),
          "exitCode" => status,
          "oom" => true,
          "ended" => true
        }

      {program, status} when is_binary(program) and is_integer(status) ->
        %{
          "message" => "#{program} process exited with code #{status}",
          "exitCode" => status,
          "ended" => true
        }
        |> then(&if state.stderr != "", do: Map.put(&1, "stderr", state.stderr), else: &1)

      _ when state.broken != nil ->
        state.broken

      _ ->
        :closed
    end
  end

  @impl true
  def code_change(_old_vsn, state, _extra), do: {:ok, migrate(state)}

  # Every older state shape migrates forward here; new fields get defaults.
  defp migrate(state),
    do:
      state
      |> Map.put_new(:program, nil)
      |> Map.put_new(:exit_status, nil)
      |> Map.put_new(:oom, false)
      |> Map.put_new(:stderr_tail, false)
      |> Map.put_new(:stderr, "")
      |> Map.put_new(:stderr_label, nil)
      |> Map.put_new(:stderr_written, nil)
      |> Map.put_new(:stop_ms, 2_000)
      |> Map.put_new(:eof_grace, nil)
      |> Map.put_new(:strict, false)
      |> Map.put_new(:generation, nil)
      |> Map.put_new(:input_ended, false)
      |> Map.put_new(:methods, %{})
      |> Map.put_new(:earlier, %{})
      |> Map.put_new(:asked, %{})
      |> Map.put_new(:offset, 0)
      |> Map.put_new(:broken, nil)
      |> Map.put_new(:log_tools, %{})
      |> Map.put_new(:last_sent, nil)
      |> Map.put_new(:undelivered, false)
      |> Map.put(:v, @state_version)

  # After what the program wrote and after what it was sent: one that goes quiet on a
  # request (a long tool run) would otherwise leave a checkpoint that never heard of it.
  defp checkpoint(state, wrote \\ true)

  defp checkpoint(%{sub: %{durable: %{dir: dir}}} = state, wrote) do
    checkpoint = %{
      dir: dir,
      wrote: wrote,
      offset: state.offset,
      channel: %{
        next_id: state.next_id,
        methods: Map.merge(state.earlier, state.methods),
        asked: state.asked,
        generation: state.generation
      }
    }

    send(state.handler, {:json_rpc, self(), {:checkpoint, checkpoint}})
    state
  end

  defp checkpoint(state, _wrote), do: state

  defp method_name({method, _tag}), do: method
  defp method_name(method), do: method

  # A blank line between messages is no message (upstream #28851).
  defp handle_line(line, state),
    do: if(String.trim(line) == "", do: state, else: handle_message(line, state))

  defp handle_message(line, state) do
    # The running tools the log has seen, so it keeps a tool's start and end only.
    tools = HalC2.ProviderLog.native(Map.get(state, :log), line, Map.get(state, :log_tools, %{}))
    state = Map.put(state, :log_tools, tools)

    case JsonRpc.decode(line, state.dialect) do
      {:response, id, reply} ->
        answered(id, reply, state)

      # A program that dies as it writes leaves half a line, or a last word that is no
      # message: its exit, which says more, gets `@grace_ms` to arrive first.
      {:invalid, line} when is_binary(line) ->
        Process.send_after(self(), {:invalid_line, line}, @grace_ms)
        state

      {:request, id, method, _params} = message ->
        heard(message, %{state | asked: Map.put(state.asked, id, method)})

      message ->
        heard(message, state)
    end
  end

  defp heard(message, %{generation: nil} = state) do
    send(state.handler, {:json_rpc, self(), message})
    state
  end

  defp heard(message, state) do
    {messages, ended, generation} = Generation.heard(state.generation, message)
    for message <- messages, do: send(state.handler, {:json_rpc, self(), message})
    state = %{state | generation: generation}

    with {id, reply} <- ended, do: settle(id, reply, state), else: (nil -> state)
  end

  defp answered(id, reply, %{generation: nil} = state), do: settle(id, reply, state)

  defp answered(id, reply, state) do
    method = method_name(state.methods[id] || state.earlier[id])

    case Generation.reply(state.generation, id, method, reply) do
      {:ok, reply, generation} -> settle(id, reply, %{state | generation: generation})
      {:hold, generation} -> %{state | generation: generation}
    end
  end

  defp settle(id, reply, state) do
    {from, pending} = Map.pop(state.pending, id)
    if from, do: reply(state, from, reply)
    {method, earlier} = Map.pop(state.earlier, id)

    if method,
      do: send(state.handler, {:json_rpc, self(), {:response_after_restart, method, reply}})

    %{state | pending: pending, earlier: earlier, methods: Map.delete(state.methods, id)}
  end

  defp reply(state, {:handler, tag}, reply),
    do: send(state.handler, {:json_rpc, self(), {:reply, tag, reply}})

  defp reply(_state, from, reply), do: GenServer.reply(from, reply)
end
