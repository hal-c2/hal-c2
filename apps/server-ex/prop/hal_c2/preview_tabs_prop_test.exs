defmodule HalC2.PreviewTabsPropTest do
  @moduledoc """
  `HalC2.Preview`'s tabs against a model of what they promise: a thread's tabs
  are listed exactly while open, closing a thread closes all of its tabs and
  no one else's, and a late success report for the page a failed navigation
  left never turns the failure back into a success, unless a new navigation has
  started since (a `Loading` report for another page than the failed one, or the MC's own navigate).
  Without a failure in between, a page that redirects back to the one it left is accepted.
  A tab is listed under the title its page last reported, cut to the 512 UTF-16 units a
  client can read and to nothing shorter; navigating from the MC keeps it.

  Commands open tabs, report navigation outcomes (`Loading`, `Success` or
  `LoadFailed` at one of two pages), navigate from the MC, close one tab, close a whole thread, and restart the
  service.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Preview

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @threads ["th-a", "th-b"]
  @pages ["http://localhost:3000/", "http://localhost:3001/"]
  @title_max 512

  property "closing a thread closes its tabs, and a late report never undoes a failure",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("preview-tabs")
            HalC2.Prop.start_services([Preview])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # tabs: slot => %{thread, title: as reported, status: {:loading | :ok | :failed, url}, left: url | nil, armed: a failure armed the guard}.
  # A slot numbers a tab so a command names it without its real id.
  def initial_state, do: %{next: 0, tabs: %{}}

  def command(state) do
    frequency(
      [
        {3, {:call, __MODULE__, :open_tab, [state.next, oneof(@threads), oneof(@pages)]}},
        {2, {:call, __MODULE__, :close_thread, [oneof(@threads)]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(state.tabs == %{},
          do: [],
          else: [
            {6,
             {:call, __MODULE__, :report,
              [
                oneof(Map.keys(state.tabs)),
                oneof([:ok, :failed, :loading]),
                oneof(@pages),
                title()
              ]}},
            {1, {:call, __MODULE__, :navigate, [oneof(Map.keys(state.tabs)), oneof(@pages)]}},
            {2, {:call, __MODULE__, :close_tab, [oneof(Map.keys(state.tabs))]}}
          ]
        )
    )
  end

  # Characters of one to four bytes, one or two UTF-16 units, around the limit and far over it.
  defp title do
    let {start, char, count} <-
          {oneof(["", "t"]), oneof(["t", "é", "漢", "😀"]),
           oneof([0, 1, 255, 256, 257, 511, 512, 513, 5_000])} do
      start <> String.duplicate(char, count)
    end
  end

  def precondition(state, {:call, _, :open_tab, [slot, _, _]}), do: slot == state.next
  def precondition(state, {:call, _, :report, [slot, _, _, _]}), do: is_map_key(state.tabs, slot)
  def precondition(state, {:call, _, :navigate, [slot, _]}), do: is_map_key(state.tabs, slot)
  def precondition(state, {:call, _, :close_tab, [slot]}), do: is_map_key(state.tabs, slot)
  def precondition(_, _), do: true

  def next_state(state, _, {:call, _, :open_tab, [slot, thread, page]}) do
    tab = %{thread: thread, title: "", status: {:loading, page}, left: nil, armed: false}
    %{state | next: state.next + 1, tabs: Map.put(state.tabs, slot, tab)}
  end

  def next_state(state, _, {:call, _, :report, [slot, kind, page, title]}) do
    tab = state.tabs[slot]
    {status, current} = tab.status

    cond do
      # The page a failure left reporting in late. Plain `Loading` only counts when
      # a failure armed the guard: a redirect back to the page it left is real.
      kind == :ok and tab.left == page and
          (status == :failed or (status == :loading and tab.armed)) ->
        state

      true ->
        {left, armed} =
          cond do
            kind == :loading and status == :failed and current != page -> {nil, false}
            kind == :failed and current != page -> {current, true}
            kind == :failed and tab.left != nil -> {tab.left, true}
            current != page -> {current, false}
            true -> {tab.left, tab.armed}
          end

        put_in(state.tabs[slot], %{
          tab
          | title: title,
            status: {kind, page},
            left: left,
            armed: armed
        })
    end
  end

  def next_state(state, _, {:call, _, :navigate, [slot, page]}),
    do:
      put_in(state.tabs[slot], %{state.tabs[slot] | status: {:ok, page}, left: nil, armed: false})

  def next_state(state, _, {:call, _, :close_tab, [slot]}),
    do: %{state | tabs: Map.delete(state.tabs, slot)}

  def next_state(state, _, {:call, _, :close_thread, [thread]}),
    do: %{state | tabs: Map.reject(state.tabs, fn {_, tab} -> tab.thread == thread end)}

  # The tabs live in memory: a restart forgets them all.
  def next_state(state, _, {:call, _, :restart, []}), do: %{state | tabs: %{}}

  # Checked against the state the command leads to.
  def postcondition(before, {:call, _, _, _} = call, result) do
    state = next_state(before, result, call)

    Enum.all?(@threads, fn thread ->
      expected =
        for({slot, tab} <- state.tabs, tab.thread == thread, do: {slot, tab.status, tab.title})
        |> Enum.sort()

      shown = listed(thread)

      Enum.map(shown, fn {slot, status, _} -> {slot, status} end) ==
        Enum.map(expected, fn {slot, status, _} -> {slot, status} end) and
        Enum.zip_with(shown, expected, fn {_, _, shown}, {_, _, title} -> cut?(shown, title) end)
        |> Enum.all?()
    end)
  end

  # As much of `title`, in whole characters, as a client can read.
  defp cut?(shown, title) do
    case String.split_at(title, String.length(shown)) do
      {^shown, ""} ->
        units(shown) <= @title_max

      {^shown, rest} ->
        units(shown) <= @title_max and units(shown <> String.first(rest)) > @title_max

      _ ->
        false
    end
  end

  defp units(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :big})), 2)

  # --- wrappers ---------------------------------------------------------------

  def open_tab(slot, thread, page) do
    {:ok, snapshot} = Preview.open(%{"threadId" => thread, "url" => page})
    Process.put({:tab, slot}, snapshot["tabId"])
    :ok
  end

  def report(slot, kind, page, title) do
    {thread, tab} = Process.get({:tab, slot}) |> then(&{thread_of(&1), &1})

    status =
      case kind do
        :ok -> %{"_tag" => "Success", "url" => page, "title" => title}
        :failed -> %{"_tag" => "LoadFailed", "url" => page, "title" => title, "code" => -1}
        :loading -> %{"_tag" => "Loading", "url" => page, "title" => title}
      end

    {:ok, _} =
      Preview.report_status(%{
        "threadId" => thread,
        "tabId" => tab,
        "navStatus" => status,
        "canGoBack" => false,
        "canGoForward" => false
      })

    :ok
  end

  def navigate(slot, page) do
    tab = Process.get({:tab, slot})
    {:ok, _} = Preview.navigate(%{"threadId" => thread_of(tab), "tabId" => tab, "url" => page})
    :ok
  end

  def close_tab(slot) do
    tab = Process.get({:tab, slot})
    {:ok, nil} = Preview.close(%{"threadId" => thread_of(tab), "tabId" => tab})
    :ok
  end

  def close_thread(thread), do: Preview.close_thread(thread)

  def restart, do: HalC2.Prop.restart_service(Preview)

  # The slots and statuses of a thread's tabs, as the model shows them.
  defp listed(thread) do
    {:ok, %{"sessions" => sessions}} = Preview.list(%{"threadId" => thread})

    for session <- sessions do
      slot = Enum.find_value(Process.get_keys(), &slot_of(&1, session["tabId"]))
      {slot, status(session["navStatus"]), session["navStatus"]["title"]}
    end
    |> Enum.sort()
  end

  defp slot_of({:tab, slot} = key, id), do: if(Process.get(key) == id, do: slot)
  defp slot_of(_, _), do: nil

  defp status(%{"_tag" => "Loading", "url" => url}), do: {:loading, url}
  defp status(%{"_tag" => "Success", "url" => url}), do: {:ok, url}
  defp status(%{"_tag" => "LoadFailed", "url" => url}), do: {:failed, url}

  defp thread_of(tab) do
    Enum.find(@threads, fn thread ->
      {:ok, %{"sessions" => sessions}} = Preview.list(%{"threadId" => thread})
      Enum.any?(sessions, &(&1["tabId"] == tab))
    end)
  end
end
