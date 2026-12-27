defmodule HalC2.AcpUrlAuthPropTest do
  @moduledoc """
  The sign-in pages agents ask to have shown (`HalC2.Acp.UrlAuth`), over two instances and
  the same few request ids, which agents choose and reuse. At most one page an instance is
  shown, the newest asked for; a request ends once, by the user opening its page, its agent
  saying it is over, its time running out or a newer one of the same instance, and what
  names another request or instance changes nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.UrlAuth

  @moduletag timeout: :infinity
  @instances ~w(one two)
  @ids ~w(a b)

  property "a page is shown until its own request ends, and each request ends once",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      HalC2.Prop.explain(
        fn ->
          HalC2.Prop.start_services([UrlAuth])
          # Requests left open at the end of the case before are answered as it stops.
          Process.put(:case, make_ref())
          Process.put(:asked, MapSet.new())

          try do
            {history, state, result} = run_commands(__MODULE__, cmds)
            if result != :ok, do: IO.puts(HalC2.Prop.report(cmds, history, state, result))

            (result == :ok and answered_once?())
            |> aggregate(command_names(cmds))
          after
            HalC2.Prop.stop_services()
          end
        end,
        fn -> %{cmds: cmds} end
      )
    end
  end

  # --- the model: the request each instance's page is of, `{id, number}`

  def initial_state, do: %{shown: %{}, asked: 0}

  def command(state) do
    instance = elements(@instances)

    frequency([
      {4, {:call, __MODULE__, :ask, [instance, elements(@ids), state.asked]}},
      {2, {:call, __MODULE__, :open, [instance, elements(@ids)]}},
      {3, {:call, __MODULE__, :complete, [instance, elements(@ids)]}},
      {1, {:call, __MODULE__, :complete, [instance, elements([nil, 7, ""])]}},
      {1, {:call, __MODULE__, :expire, [instance, elements(@ids)]}}
    ])
  end

  # A shrunk run keeps each request's own number.
  def precondition(state, {:call, _, :ask, [_, _, number]}), do: number >= state.asked
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :ask, [instance, id, number]}),
    do: %{state | shown: Map.put(state.shown, instance, {id, number}), asked: number + 1}

  def next_state(state, _result, {:call, _, _ends, [instance, id]}) do
    case state.shown[instance] do
      {^id, _number} -> %{state | shown: Map.delete(state.shown, instance)}
      _ -> state
    end
  end

  # Each command answers with what ended by it, and the pages shown after.
  def postcondition(state, {:call, _, op, [instance | _]} = call, {ended, pages}) do
    after_it = next_state(state, nil, call).shown
    before = state.shown[instance]

    expected =
      if before != nil and after_it[instance] != before,
        do: [{elem(before, 1), answer(op)}],
        else: []

    ended == expected and pages == Map.new(after_it, fn {on, {id, _}} -> {on, id} end)
  end

  defp answer(:open), do: "accept"
  defp answer(:complete), do: "cancel"
  defp answer(_ask_or_expire), do: "decline"

  # --- commands

  def ask(instance, id, number) do
    page = %{"mode" => "url", "url" => "https://a.test/#{number}", "elicitationId" => id}
    owner = self()
    this = Process.get(:case)

    {:ok, asking} =
      Task.start(fn ->
        send(owner, {:ended, this, number, UrlAuth.request(instance, page)["action"]})
      end)

    await_page(instance, "https://a.test/#{number}", asking)
    seen()
  end

  def open(instance, id) do
    {:ok, %{"accepted" => _}} =
      UrlAuth.accept(%{"instanceId" => instance, "elicitationId" => id})

    seen()
  end

  def complete(instance, id) do
    :ok = UrlAuth.complete(instance, %{"elicitationId" => id})
    seen()
  end

  # The request's time running out, as its timer says.
  def expire(instance, id) do
    send(Process.whereis(UrlAuth), {:expire, instance, id})
    seen()
  end

  # The page of `url` is up once its server has taken the request.
  defp await_page(instance, url, asking) do
    :sys.get_state(UrlAuth)

    unless match?(%{"url" => ^url}, UrlAuth.action(instance)) do
      true = Process.alive?(asking)
      await_page(instance, url, asking)
    end
  end

  # What has ended is told by the task that asked, which has its answer already.
  defp seen do
    pending = :sys.get_state(UrlAuth)
    open = MapSet.new(pending, fn {_, %{action: action}} -> number(action["url"]) end)
    waiting = Process.get(:asked)
    ended = for number <- MapSet.difference(waiting, open), do: {number, await_end(number)}
    Process.put(:asked, open)

    pages =
      for on <- @instances,
          action = UrlAuth.action(on),
          into: %{},
          do: {on, action["elicitationId"]}

    {ended, pages}
  end

  defp number("https://a.test/" <> number), do: String.to_integer(number)

  defp await_end(number) do
    this = Process.get(:case)

    receive do
      {:ended, ^this, ^number, action} -> action
    after
      5_000 -> :never
    end
  end

  # A second answer to a request would still be here.
  defp answered_once? do
    this = Process.get(:case)

    receive do
      {:ended, ^this, _, _} -> false
    after
      0 -> true
    end
  end
end
