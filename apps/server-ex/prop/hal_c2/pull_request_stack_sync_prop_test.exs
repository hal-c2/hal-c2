defmodule HalC2.PullRequestStackSyncPropTest do
  @moduledoc """
  A state machine over two threads and the four pull requests they may link, against
  `HalC2.PullRequests.Sync` reading their native stack from a fake `gh`: links made, removed
  and made again, pull requests changing, the stack changing, one pull request's stack
  lookup failing or answered unreadably and answered again, `request/1`, the Sync process
  restarting, and a layer put on top between two answers of one sweep. (`HalC2.PullRequestSyncPropTest`
  has the pull requests themselves, all outside any stack.)

  The model keeps what each link last showed and checks, after every sweep:

  - the stack of a pull request is asked for when a link to it was never read or shows an
    older state of it, on a request, and until it is answered; and never otherwise;
  - a stack read for one layer is what the links to every other layer show, in both threads
    (upstream #20415), whatever each showed, except one never read, which waits for its own
    read;
  - a thread with a read link to a layer has a link to every layer, except one the user
    unlinked;
  - a lookup that failed changes nothing on any link; only the host saying that the pull
    request is in no stack takes one away;
  - when the stack changes between two answers of a sweep, every link that was read shows
    the later one.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity, capture_log: true

  @threads ~w(t1 t2)
  @numbers [1, 2, 3, 4]
  @stacks [[], [1, 2], [2, 3], [1, 2, 3], [2, 3, 4], [1, 2, 3, 4]]
  @fake_gh Path.expand("../../test/support/fake_gh.py", __DIR__)

  property "a stack read for one layer reaches the links of them all, and a failed read none",
    numtests: HalC2.Prop.numtests(40),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-stack-sync")

            {history, state, result} =
              try do
                fake_host(home)

                HalC2.Prop.start_services([
                  {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
                  HalC2.Settings,
                  HalC2.Streams,
                  HalC2.Shell,
                  HalC2.PullRequests.Refreshes,
                  {HalC2.PullRequests.Sync, interval: nil}
                ])

                threads(home)
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
                HalC2.Prop.restore_env()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # links: %{{thread, number} => %{stack: the layers it shows or nil, read: the revision of
  # the pull request it shows or nil, unlinked: whether the user unlinked it}}; host: the
  # stack, bottom to top; revisions: %{number => how often the pull request changed};
  # failing: %{number => how its lookup fails}; wanted: the numbers to be asked about
  # whatever their links show; asked: those the last command had asked about.
  def initial_state,
    do: %{
      links: %{},
      host: [],
      revisions: Map.new(@numbers, &{&1, 0}),
      failing: %{},
      wanted: MapSet.new(),
      asked: MapSet.new()
    }

  def command(state) do
    linked = for {{thread, n}, %{unlinked: false}} <- state.links, do: [thread, n]

    grown =
      for stack <- @stacks, stack != state.host, List.starts_with?(stack, state.host), do: stack

    frequency(
      [
        {5, {:call, __MODULE__, :link, [oneof(@threads), oneof(@numbers)]}},
        {4, {:call, __MODULE__, :host_stacks, [oneof(@stacks)]}},
        {4, {:call, __MODULE__, :changes, [oneof(@numbers)]}},
        {3, {:call, __MODULE__, :fails, [oneof(@numbers), oneof([:bad_gateway, :unreadable])]}},
        {3, {:call, __MODULE__, :answers, [oneof(@numbers)]}},
        {6, {:call, __MODULE__, :sweep, []}},
        {2, {:call, __MODULE__, :request, [oneof(@numbers)]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(linked == [],
          do: [],
          else: [
            {2, let([thread, n] <- oneof(linked), do: {:call, __MODULE__, :unlink, [thread, n]})}
          ]
        ) ++
        if(grown == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :grows, [state.host, oneof(grown)]}},
            {if(state.host == [], do: 3, else: 10),
             {:call, __MODULE__, :stacked, [state.host, oneof(grown), oneof(@threads)]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :unlink, [thread, n]}),
    do: match?(%{unlinked: false}, state.links[{thread, n}])

  def precondition(state, {:call, _, name, [from, to | _]}) when name in [:grows, :stacked],
    do: state.host == from and List.starts_with?(to, from)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :link, [thread, n]}) do
    case state.links[{thread, n}] do
      %{unlinked: false} -> swept(state)
      _ -> swept(put_in(state.links[{thread, n}], new_link()))
    end
  end

  def next_state(state, result, {:call, module, :stacked, [_from, to, thread]}),
    do: next_state(%{state | host: to}, result, {:call, module, :link, [thread, List.last(to)]})

  # A link of a stack is kept as unlinked, so no later read links it again.
  def next_state(state, _result, {:call, _, :unlink, [thread, n]}) do
    listed? =
      Enum.any?(state.links, fn {{t, _}, link} -> t == thread and n in (link.stack || []) end)

    link = state.links[{thread, n}]

    links =
      if listed? or link.stack != nil or link.layer?,
        do: Map.put(state.links, {thread, n}, %{link | unlinked: true}),
        else: Map.delete(state.links, {thread, n})

    swept(%{state | links: links})
  end

  def next_state(state, _result, {:call, _, :host_stacks, [stack]}), do: %{state | host: stack}
  def next_state(state, _result, {:call, _, :changes, [n]}), do: changed(state, [n])

  def next_state(state, _result, {:call, _, :fails, [n, how]}),
    do: put_in(state.failing[n], how)

  def next_state(state, _result, {:call, _, :answers, [n]}),
    do: %{state | failing: Map.delete(state.failing, n)}

  def next_state(state, _result, {:call, _, :sweep, []}), do: swept(state)

  def next_state(state, _result, {:call, _, :request, [n]}),
    do: swept(%{state | wanted: MapSet.put(state.wanted, n)})

  def next_state(state, _result, {:call, _, :restart, []}),
    do: swept(%{state | wanted: MapSet.new()})

  def next_state(state, _result, {:call, _, :grows, [_from, to]}),
    do: swept(changed(%{state | host: to}, @numbers))

  defp changed(state, numbers),
    do: %{
      state
      | revisions:
          Map.new(state.revisions, fn {n, r} -> {n, r + if(n in numbers, do: 1, else: 0)} end)
    }

  defp new_link(layer? \\ false), do: %{stack: nil, read: nil, unlinked: false, layer?: layer?}

  # Sweeps until one has nothing left to ask but what fails.
  defp swept(state), do: swept(%{state | asked: MapSet.new()}, MapSet.new())

  defp swept(state, failed) do
    shown = for {{_, n}, %{unlinked: false} = link} <- state.links, do: {n, link}
    state = %{state | wanted: MapSet.intersection(state.wanted, MapSet.new(shown, &elem(&1, 0)))}

    due =
      for {n, link} <- shown,
          n in state.wanted or link.read != state.revisions[n],
          n not in failed,
          uniq: true,
          do: n

    case due do
      [] ->
        state

      [n | _] ->
        state = %{state | asked: MapSet.put(state.asked, n)}

        if state.failing[n],
          do: swept(%{state | wanted: MapSet.put(state.wanted, n)}, MapSet.put(failed, n)),
          else: swept(read(state, n), failed)
    end
  end

  # `n` read, and its stack.
  defp read(state, n) do
    stack = if n in state.host, do: state.host

    links =
      Map.new(state.links, fn
        {{_, ^n} = key, %{unlinked: false} = link} ->
          {key, %{link | read: state.revisions[n], stack: stack}}

        {{_, m} = key, %{unlinked: false, read: read} = link} when read != nil ->
          {key, if(m in (stack || []), do: %{link | stack: stack}, else: link)}

        kept ->
          kept
      end)

    layers =
      for {{thread, m}, %{unlinked: false, read: read}} when read != nil <- links,
          m in (stack || []),
          layer <- stack,
          into: %{},
          do: {{thread, layer}, new_link(true)}

    %{state | links: Map.merge(layers, links), wanted: MapSet.delete(state.wanted, n)}
  end

  def postcondition(state, {:call, _, name, _args} = call, result)
      when name in [:link, :stacked, :unlink, :sweep, :request, :restart] do
    %{links: links, asked: asked} = next_state(state, nil, call)
    result == {MapSet.to_list(asked), shown(links)}
  end

  # During the sweep that saw both stacks, the last answer that named one is what every
  # link of its layers that was read shows; after the next, the later stack is.
  def postcondition(state, {:call, _, :grows, _} = call, {{asked, during}, {_, later}}) do
    last =
      asked
      |> Enum.reject(&state.failing[&1])
      |> Enum.with_index(
        &{&1, if(&2 == 0, do: state.host, else: next_state(state, nil, call).host)}
      )
      |> Enum.filter(fn {n, stack} -> n in stack end)
      |> List.last()

    agreed? =
      last == nil or
        Enum.all?(during, fn {{_, n}, {stack, read}} ->
          read == nil or n not in elem(last, 1) or stack == elem(last, 1)
        end)

    agreed? and later == shown(next_state(state, nil, call).links)
  end

  def postcondition(_state, _call, _result), do: true

  defp shown(links),
    do:
      for(
        {key, %{unlinked: false} = link} <- links,
        into: %{},
        do: {key, {link.stack, link.read}}
      )

  # --- commands -------------------------------------------------------------------

  def link(thread, n), do: observed(fn -> dispatch(thread, "link", n) end)
  def unlink(thread, n), do: observed(fn -> dispatch(thread, "unlink", n) end)
  def sweep, do: observed(fn -> :ok end)

  def request(n),
    do:
      observed(fn ->
        HalC2.PullRequests.Sync.request(%{"repository" => "acme/app", "number" => n})
      end)

  def restart, do: observed(fn -> HalC2.Prop.restart_service(HalC2.PullRequests.Sync) end)

  # A layer is put on top, and linked to `thread`.
  def stacked(_from, to, thread) do
    host_stacks(to)
    link(thread, List.last(to))
  end

  def host_stacks(stack), do: host(%{host() | stack: stack})
  def changes(n), do: host(update_in(host().revisions[n], &(&1 + 1)))
  def fails(n, how), do: host(put_in(host().failing[n], how))
  def answers(n), do: host(%{host() | failing: Map.delete(host().failing, n)})

  # The stack is `to` from the first answer on; then every pull request changes, and is
  # read again.
  def grows(_from, to) do
    first = calls()
    host(%{host() | stack: to}, host().stack)
    {_, during} = observed(fn -> :ok end)
    asked = Enum.drop(calls(), length(first))

    host(%{host() | revisions: Map.new(host().revisions, fn {n, r} -> {n, r + 1} end)})
    {{asked, during}, observed(fn -> :ok end)}
  end

  # The numbers whose stack was asked for while `fun` ran and the sweeps after it, and
  # what each link shows then. Four sweeps: a link read, the layers it brings, theirs in
  # the other thread, and one with nothing left.
  defp observed(fun) do
    before = length(calls())
    fun.()

    for _ <- 1..4 do
      flush()
      :ok = HalC2.PullRequests.Sync.sweep()
    end

    flush()
    {calls() |> Enum.drop(before) |> Enum.uniq() |> Enum.sort(), links()}
  end

  defp flush do
    for thread <- @threads, do: :ok = HalC2.Streams.flush_shell(thread)
    :sys.get_state(HalC2.Shell)
    for _ <- 1..3, do: :sys.get_state(HalC2.PullRequests.Sync, :infinity)
  end

  defp links do
    for thread <- @threads,
        state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread)),
        link <- links_of(HalC2.StreamState.get(state, "thread")[thread]),
        into: %{} do
      stack = link["stack"] && Enum.map(link["stack"]["layers"], & &1["number"])
      title = link["snapshot"]["title"]
      {{thread, link["number"]}, {stack, title && String.to_integer(title)}}
    end
  end

  defp links_of(thread),
    do: thread |> HalC2.Projection.PullRequests.of() |> HalC2.Projection.PullRequests.visible()

  defp dispatch(thread, verb, n) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.#{verb}",
        "threadId" => thread,
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => n,
        "url" => "https://github.com/acme/app/pull/#{n}",
        "source" => "manual"
      })
  end

  # --- the fake host --------------------------------------------------------------

  defp threads(home) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "demo",
        "title" => "demo",
        "workspaceRoot" => Path.join(home, "work")
      })

    HalC2.Streams.flush_shell("demo")

    for thread <- @threads do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => thread,
          "projectId" => "demo",
          "title" => thread,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        })
    end

    flush()
  end

  defp fake_host(home) do
    Process.put({__MODULE__, :home}, home)
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    git = &System.cmd("git", &1, cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
    {_, 0} = git.(~w(init -q -b main))
    {_, 0} = git.(~w(remote add origin https://github.com/acme/app.git))
    File.write!(path("calls.jsonl"), "")
    HalC2.Prop.put_system_env("FAKE_GH_RULES", path("rules.json"))
    HalC2.Prop.put_system_env("FAKE_GH_LOG", path("calls.jsonl"))
    HalC2.Prop.put_env(:gh_command, @fake_gh)
    host(%{stack: [], revisions: initial_state().revisions, failing: %{}})
  end

  defp path(name), do: Path.join(Process.get({__MODULE__, :home}), name)
  defp host, do: Process.get({__MODULE__, :host})

  # The host answers as `host` says from now on, its first answer given with the stack
  # `first`.
  defp host(host, first \\ nil) do
    Process.put({__MODULE__, :host}, host)
    revisions = host.revisions

    HalC2.Prop.put_env(:pull_request_reader, fn refs ->
      Map.new(refs, &{&1, summary(&1["number"], revisions[&1["number"]])})
    end)

    File.write!(path("next.json"), JSON.encode!(rules(host, %{})))

    if first,
      do:
        File.write!(
          path("rules.json"),
          JSON.encode!(
            rules(%{host | stack: first}, %{
              "run" => "mv '#{path("next.json")}' '#{path("rules.json")}'"
            })
          )
        ),
      else: File.rename!(path("next.json"), path("rules.json"))

    :ok
  end

  defp summary(n, revision),
    do: %{
      "title" => "#{revision}",
      "state" => "open",
      "isDraft" => false,
      "headBranch" => "layer-#{n}",
      "baseBranch" => "main",
      "updatedAt" => "2026-03-01T00:00:00Z"
    }

  # GitHub's list of the stacks a pull request is in, empty for none:
  # https://docs.github.com/en/rest/pulls/stacks#list-stacks
  defp rules(host, answered) do
    for n <- @numbers do
      asked = %{"args" => ["repos/acme/app/stacks?pull_request=#{n}"]}

      case host.failing[n] do
        nil -> asked |> Map.merge(answered) |> Map.put("stdout", stacks(n, host.stack))
        :bad_gateway -> Map.merge(asked, %{"stderr" => "HTTP 502: Bad Gateway", "exit" => 1})
        :unreadable -> Map.put(asked, "stdout", %{"message" => "Try again."})
      end
    end
  end

  defp stacks(n, stack) do
    if n in stack,
      do: [
        %{
          "id" => 42,
          "number" => 7,
          "base" => %{"ref" => "main"},
          "pull_requests" =>
            for(
              m <- stack,
              do: %{"number" => m, "state" => "open", "head" => %{"ref" => "layer-#{m}"}}
            )
        }
      ],
      else: []
  end

  # The numbers whose stack GitHub was asked for, in order.
  defp calls do
    for line <- path("calls.jsonl") |> File.read!() |> String.split("\n", trim: true),
        [_, n] <-
          Regex.scan(~r/stacks\?pull_request=(\d+)/, Enum.join(JSON.decode!(line)["args"], " ")),
        do: String.to_integer(n)
  end
end
