defmodule HalC2.LoginShellRefreshPropTest do
  @moduledoc """
  `HalC2.LoginShell.Refresh` under rescans and a shell that answers when the test says:
  at most one read runs at a time (a shell that hangs gets no second one beside it, so
  no late answer can follow a newer one), every caller waiting on it is answered when it
  ends and none before, and the folders are those of the reads that answered, newest
  first, each once. A read that fails or crashes changes nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.LoginShell.Refresh

  @variable "HAL_C2_PROP_LOGIN_PATH"
  @folders ~w(/a /b /c /d)

  property "one read at a time, and everyone waiting on it gets its folders",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall commands <- commands(__MODULE__) do
      owner = self()
      System.delete_env(@variable)

      {:ok, server} =
        Refresh.start_link(
          name: :login_shell_refresh_prop,
          variable: @variable,
          read: fn ->
            send(owner, {:reading, self()})

            receive do
              {:answer, :crash} -> exit(:boom)
              {:answer, folders} -> folders && Enum.join(folders, ":")
            end
          end
        )

      Process.put(:pending, [])
      Process.delete(:reader)
      {history, state, result} = run_commands(__MODULE__, commands)

      # Ends a read the case left running.
      if reader = Process.get(:reader), do: Process.exit(reader, :kill)
      GenServer.stop(server)
      System.delete_env(@variable)

      (result == :ok)
      |> when_fail(
        IO.puts("history: #{inspect(history)}\nstate: #{inspect(state)}\n#{inspect(result)}")
      )
    end
  end

  def initial_state, do: %{waiting: 0, folders: []}

  def command(%{waiting: 0}), do: {:call, __MODULE__, :ask, []}

  def command(_model) do
    frequency([
      {2, {:call, __MODULE__, :ask, []}},
      {1, {:call, __MODULE__, :finish, [answer()]}}
    ])
  end

  defp answer, do: oneof([nil, :crash, resize(4, list(oneof(@folders)))])

  def precondition(%{waiting: waiting}, {:call, _, :finish, _}), do: waiting > 0
  def precondition(_model, _call), do: true

  def next_state(model, _result, {:call, _, :ask, []}),
    do: %{model | waiting: model.waiting + 1}

  def next_state(model, _result, {:call, _, :finish, [answer]}) do
    folders =
      if is_list(answer), do: Enum.uniq(answer ++ model.folders), else: model.folders

    %{waiting: 0, folders: folders}
  end

  # A read starts for the first caller only.
  def postcondition(model, {:call, _, :ask, []}, {started, answered}),
    do: started == (model.waiting == 0) and answered == 0

  def postcondition(model, {:call, _, :finish, _} = call, {answers, folders}),
    do:
      answers == List.duplicate(:ok, model.waiting) and
        folders == next_state(model, nil, call).folders

  # The call is in the server's mailbox before `:sys.get_state`, so it has been handled.
  def ask do
    request = :gen_server.send_request(:login_shell_refresh_prop, :refresh)
    Process.put(:pending, [request | Process.get(:pending)])
    _ = :sys.get_state(:login_shell_refresh_prop)

    started =
      receive do
        {:reading, reader} ->
          Process.put(:reader, reader)
          true
      after
        if(Process.get(:reader), do: 0, else: 2_000) -> false
      end

    answered =
      Enum.count(Process.get(:pending), fn request ->
        :gen_server.wait_response(request, 0) != :timeout
      end)

    {started, answered}
  end

  def finish(answer) do
    send(Process.delete(:reader), {:answer, answer})

    answers =
      for request <- Process.get(:pending) do
        case :gen_server.wait_response(request, 5_000) do
          {:reply, reply} -> reply
          other -> other
        end
      end

    Process.put(:pending, [])
    {answers, String.split(System.get_env(@variable, ""), ":", trim: true)}
  end
end
