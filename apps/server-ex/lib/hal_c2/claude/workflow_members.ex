defmodule HalC2.Claude.WorkflowMembers do
  @moduledoc """
  The agents of one Claude workflow (its members), each a subagent of the workflow with a
  thread of its own (`HalC2.Orchestration.NativeSubagent`).

  Claude reports who they are and how far they got in the workflow's progress
  (`heard/3`), and what they do only in the transcript it keeps of each:
  `<transcriptDir>/agent-<agentId>.jsonl`. Each `look/2` writes what a member's transcript
  gained since the last one into its thread. A member that finished is settled a little
  later (`settle/4`), as its last lines may reach the disk after Claude says it is done.

  A workflow is plain data, kept with the runtime's checkpoint, so a look after the MC
  restarted goes on from where the last one stopped. What a transcript's blocks become in
  a thread is the runtime's to say: `writer` holds `block`, which writes one
  (`fn block, key, sub -> sub end`), and `cut`, which ends the calls still open.

  The workflow's own subagent records them all (`OrchestrationV2SubagentWorkflow`): its
  phases, and of each member how far it got, what it ran on, its counts and times. That is
  stored whole each time it changes, so it leaves out what a member was asked and answered,
  which its thread has.
  """

  alias HalC2.{AgentSandbox, AgentSessions}
  alias HalC2.Claude.{FilePatch, FileTail, Provider}
  alias HalC2.Orchestration.NativeSubagent

  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @states %{
    "queued" => "pending",
    "start" => "running",
    "done" => "completed",
    "error" => "failed"
  }
  @ended ~w(completed failed)
  @counts [
    totalTokens: "tokens",
    toolCalls: "toolCalls",
    durationMs: "durationMs"
  ]
  @times [queuedAt: "queuedAt", startedAt: "startedAt"]
  # The last millisecond a `DateTime` has.
  @latest 253_402_300_799_999
  # What a member's next try has of its own.
  @of_a_try [:result, :completedAt | Keyword.keys(@counts) ++ Keyword.keys(@times)]

  @type writer :: %{block: (map, String.t(), map -> map), cut: (map -> map)}

  @doc """
  The workflow called `name` that the subagent `sub` runs, started in the turn `ids`; its
  members are `sub`'s.
  """
  def new(ids, sub, name \\ nil) do
    %{
      sub: Map.take(sub, [:id, :thread]),
      name: name,
      handles: %{},
      totals: %{},
      phases: %{},
      stopping: false,
      ids: %{
        driver: sub.driver,
        instance: HalC2.Orchestration.Entities.instance(ids),
        thread: sub.child,
        run: nil,
        root_node: sub.root,
        provider_thread: nil
      },
      native: sub.native,
      dir: nil,
      projects: nil,
      members: %{}
    }
  end

  @doc """
  The workflow as its launch's result describes it (`runId`, `transcriptDir`,
  `scriptPath`). Its members' transcripts are read only while that folder is in
  `projects`, where Claude keeps its transcripts.
  """
  def launched(workflow, %{"transcriptDir" => dir} = result, projects) do
    handles =
      Map.filter(Map.take(result, ~w(runId transcriptDir scriptPath)), fn {_, handle} ->
        is_binary(handle) and handle != ""
      end)

    recorded(%{workflow | dir: dir, projects: projects, handles: handles}, workflow)
  end

  @doc """
  Takes in a progress report's `workflow_progress`, starting the members it is the first to
  name, and its `usage`. Also gives the members it says ended, as `{index, attempt}`, for
  `settle/4`.
  """
  def heard(was, %{"workflow_progress" => entries} = report, writer) do
    {workflow, ended} = Enum.reduce(entries, {was, []}, &heard_entry(&1, &2, writer))
    {workflow |> total(report["usage"]) |> recorded(was), ended}
  end

  defp heard_entry(entry, {workflow, ended}, writer) do
    if phase = phase(entry) do
      {put_in(workflow.phases[phase["index"]], phase), ended}
    else
      with {index, said} <- said(entry),
           was = workflow.members[index],
           %{} = member <- member(workflow, index, was, said, writer) do
        new? = was == nil or {was.attempt, was.ended} != {member.attempt, member.ended}
        ended = if member.ended && new?, do: [{index, member.attempt} | ended], else: ended
        {put_in(workflow.members[index], member), ended}
      else
        _ -> {workflow, ended}
      end
    end
  end

  defp phase(%{"type" => "workflow_phase", "index" => index, "title" => title})
       when is_integer(index) and index >= 0 and is_binary(title) do
    if String.trim(title) != "", do: %{"index" => index, "title" => title}
  end

  defp phase(_entry), do: nil

  defp total(workflow, %{} = usage) do
    said = %{
      "totalTokens" => usage["total_tokens"],
      "toolCalls" => usage["tool_uses"],
      "durationMs" => usage["duration_ms"]
    }

    update_in(workflow.totals, &Map.merge(&1, Map.filter(said, fn {_, n} -> count?(n) end)))
  end

  defp total(workflow, _usage), do: workflow

  defp count?(value), do: is_integer(value) and value >= 0
  defp time?(value), do: count?(value) and value <= @latest

  # Writes the workflow's record when it is not what it was.
  defp recorded(workflow, was) do
    record = record(workflow)
    if record != record(was), do: NativeSubagent.workflow(workflow.sub, record)
    workflow
  end

  defp record(workflow) do
    members = Enum.sort_by(workflow.members, &elem(&1, 0))

    %{
      "phases" => workflow.phases |> Map.values() |> Enum.sort_by(& &1["index"]),
      "agents" => for({index, member} <- members, do: agent(index, member, workflow.ids.instance))
    }
    |> Map.merge(workflow.totals)
    |> known("name", workflow.name)
    |> known("runHandles", if(workflow.handles != %{}, do: workflow.handles))
  end

  defp agent(index, %{fields: fields} = member, instance) do
    state = member.ended || member.state

    of_try =
      for key <- [:phaseIndex, :phaseTitle | @of_a_try -- [:result]],
          value = fields[key],
          into: %{},
          do: {Atom.to_string(key), value}

    of_try
    |> Map.merge(%{
      "index" => index,
      "label" => fields.title,
      "childThreadId" => member.sub.child,
      "state" => if(state == "pending", do: "queued", else: state),
      "attempt" => member.attempt
    })
    |> known("agentId", fields[:agent])
    |> known("model", fields[:model] && Provider.slug(fields.model, instance))
    |> known("effort", member.ran[:effort])
    |> known("speed", member.ran[:speed])
  end

  defp known(record, _key, nil), do: record
  defp known(record, key, value), do: Map.put(record, key, value)

  # What an entry says of a member. Claude says `start` once it is scheduled; it runs only
  # from its `startedAt` (upstream's `parseAgent`).
  defp said(%{"type" => "workflow_agent", "index" => index, "label" => label} = entry)
       when is_integer(index) and index >= 0 and is_binary(label) and label != "" do
    state =
      if entry["state"] == "start" and not time?(entry["startedAt"]),
        do: "pending",
        else: Map.get(@states, entry["state"], "running")

    texts =
      for {key, name} <- [
            agent: "agentId",
            model: "model",
            phaseTitle: "phaseTitle",
            prompt: "promptPreview",
            result: "resultPreview"
          ],
          value = entry[name],
          is_binary(value) and value != "",
          do: {key, value}

    counts =
      for {key, name} <- [{:phaseIndex, "phaseIndex"} | @counts],
          count?(entry[name]),
          do: {key, entry[name]}

    # It ended when it last got further, not when Claude says so.
    times =
      for {key, name} <-
            if(state in @ended, do: [completedAt: "lastProgressAt"], else: []) ++ @times,
          time?(entry[name]),
          do: {key, entry[name]}

    fields = Map.new([{:title, label} | texts ++ counts ++ times])

    attempt = if is_integer(entry["attempt"]), do: entry["attempt"]
    {index, %{state: state, attempt: attempt, fields: fields}}
  end

  defp said(_entry), do: nil

  defp member(workflow, index, nil, said, _writer) do
    model = said.fields[:model]

    sub =
      NativeSubagent.start(workflow.ids, "#{workflow.native}:agent:#{index}", %{
        "prompt" => said.fields[:prompt] || said.fields.title,
        "title" => said.fields.title,
        "model" => model && Provider.slug(model, workflow.ids.instance),
        # The workflow's own is no word on its agents'.
        "effort" => nil,
        "status" => if(said.state == "pending", do: "pending", else: "running"),
        "startedAt" => iso(said.fields[:startedAt])
      })

    member = %{
      sub: sub,
      state: "running",
      attempt: said.attempt || 1,
      fields: said.fields,
      tail: nil,
      # What its latest reply ran on, as its transcript says.
      ran: %{},
      # How it ended, and whether its thread shows that yet (`settle/4`).
      ended: nil,
      done: false
    }

    if said.state in @ended,
      do: ended_as(%{member | state: said.state}, status(workflow, said.state)),
      else: %{member | state: said.state}
  end

  defp member(workflow, _index, was, said, writer) do
    attempt = said.attempt || was.attempt

    cond do
      attempt < was.attempt ->
        nil

      attempt > was.attempt ->
        again(workflow, %{was | attempt: attempt}, said, writer)

      # A late report of the same attempt only adds what was not known.
      (was.state in @ended and said.state != was.state) or
          (was.state == "running" and said.state == "pending") ->
        described(was, Map.merge(said.fields, was.fields), workflow)

      true ->
        was
        |> described(Map.merge(was.fields, said.fields), workflow)
        |> shown(said.state, workflow)
    end
  end

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # Claude calls an agent the user's stop cut short failed.
  defp status(%{stopping: true}, "failed"), do: "cancelled"
  defp status(_workflow, state), do: state

  # Claude says it ended: when it last got further, else after the time it took.
  defp ended_as(%{fields: fields} = member, status) do
    took = fields[:startedAt] && fields[:durationMs] && fields.startedAt + fields.durationMs
    ended_at(member, status, if(took && time?(took), do: took, else: now()))
  end

  defp ended_at(member, status, at),
    do: %{member | ended: status, fields: Map.put_new(member.fields, :completedAt, at)}

  defp now, do: System.system_time(:millisecond)

  # Claude runs the member again: the same subagent, whose thread goes on. What the last
  # try left open ended with it.
  defp again(workflow, was, said, writer) do
    # What the last try wrote is read here, for the last time.
    was = if was.done, do: was, else: read(workflow, was, writer)

    sub =
      if was.done do
        state = HalC2.Streams.state(was.sub.thread)
        entity = HalC2.StreamState.fetch(state, "subagent", was.sub.id)
        if entity, do: NativeSubagent.resume(workflow.ids, entity, nil), else: was.sub
      else
        writer.cut.(was.sub)
      end

    fields = Map.merge(Map.drop(was.fields, @of_a_try), said.fields)
    was = %{was | sub: sub, state: "running", ran: %{}, ended: nil, done: false}
    was |> described(fields, workflow) |> shown(said.state, workflow)
  end

  defp described(was, fields, workflow) do
    if {fields[:prompt], fields.title} != {was.fields[:prompt], was.fields.title},
      do: NativeSubagent.prompt(was.sub, fields[:prompt] || fields.title, fields.title)

    if fields[:model] != was.fields[:model],
      do:
        NativeSubagent.reported(was.sub, %{
          "model" => Provider.slug(fields.model, workflow.ids.instance)
        })

    # Another agent has a transcript of its own.
    tail = if fields[:agent] == was.fields[:agent], do: was.tail
    %{was | fields: fields, tail: tail}
  end

  defp shown(%{state: state} = member, state, _workflow), do: member

  defp shown(member, state, workflow) when state in @ended,
    do: ended_as(%{member | state: state}, status(workflow, state))

  defp shown(member, state, _workflow) do
    NativeSubagent.show(member.sub, state, iso(member.fields[:startedAt]))
    %{member | state: state}
  end

  @doc "Writes what each member at work did since the last look into its thread."
  def look(workflow, writer) do
    members =
      Map.new(workflow.members, fn {index, member} ->
        {index, if(member.done, do: member, else: read(workflow, member, writer))}
      end)

    recorded(%{workflow | members: members}, workflow)
  end

  @doc """
  Whether the user is stopping the workflow: an agent Claude then says failed was cancelled.
  """
  def stopping(workflow, stopping?), do: %{workflow | stopping: stopping?}

  @doc """
  Ends member `index` as Claude said try `attempt` of it did, after a last look: a call
  still open was cut short. A member running again since is left alone.
  """
  def settle(workflow, index, attempt, writer) do
    case workflow.members[index] do
      %{done: false, attempt: ^attempt, ended: status} = member when status != nil ->
        recorded(
          put_in(workflow.members[index], finish(workflow, member, status, writer)),
          workflow
        )

      _ ->
        workflow
    end
  end

  @doc """
  The workflow ended as `status`, having used `usage`, and with it the members that had
  not. Gives those now to be settled, as `heard/3` does.
  """
  def ended(workflow, status, usage \\ nil) do
    members =
      Map.new(workflow.members, fn {index, member} ->
        {index, if(member.ended, do: member, else: ended_at(member, status, now()))}
      end)

    ending = for {index, was} <- workflow.members, was.ended == nil, do: {index, was.attempt}
    {%{workflow | members: members} |> total(usage) |> recorded(workflow), ending}
  end

  @doc "Settles every member at once, those still at work as `status`: nothing more will come."
  def finish_all(workflow, status, writer) do
    {workflow, _} = ended(workflow, status)

    Enum.reduce(workflow.members, workflow, fn {index, member}, workflow ->
      settle(workflow, index, member.attempt, writer)
    end)
  end

  @doc "The members whose threads do not show their end yet, as `{index, member}`."
  def open(workflow), do: Enum.reject(workflow.members, fn {_, member} -> member.done end)

  defp finish(workflow, member, status, writer) do
    member = read(workflow, member, writer)
    sub = writer.cut.(member.sub)
    partial = member.fields[:result]

    # With no reply in its transcript, the start of it Claude reports (upstream's words).
    result =
      NativeSubagent.said(sub) ||
        if(partial, do: "Partial answer from workflow progress:\n\n#{partial}")

    at = iso(member.fields.completedAt)
    %{member | sub: NativeSubagent.finish(sub, status, result, at: at), done: true}
  end

  defp read(workflow, member, writer) do
    case member.tail || transcript(workflow, member.fields[:agent]) do
      nil ->
        member

      tail ->
        if inside?(Path.dirname(tail.path), workflow.projects),
          do: %{member | tail: tail} |> drain(writer) |> reported(member, workflow),
          else: member
    end
  end

  defp reported(%{ran: %{effort: effort}} = member, was, %{ids: ids}) do
    if effort != was.ran[:effort] do
      offers? = &Provider.offers_option?(&1, "effort", ids.instance)
      NativeSubagent.reported(member.sub, %{"effort" => effort}, offers?)
    end

    member
  end

  defp reported(member, _was, _workflow), do: member

  defp transcript(%{dir: dir}, agent) when is_binary(dir) and is_binary(agent) do
    if agent =~ @id,
      do: FileTail.new(Path.join(AgentSessions.real_path(dir), "agent-#{agent}.jsonl"))
  end

  defp transcript(_workflow, _agent), do: nil

  # Claude's word for a folder is no reason to read outside its transcripts, nor is a link
  # put in its place since.
  defp inside?(dir, projects),
    do:
      AgentSessions.real_path(dir) == dir and
        AgentSandbox.within?(dir, AgentSessions.real_path(projects))

  defp drain(%{tail: tail} = member, writer) do
    case FileTail.lines(tail) do
      {[], ^tail} ->
        member

      {lines, tail} ->
        lines |> Enum.reduce(%{member | tail: tail}, &write(&1, &2, writer)) |> drain(writer)
    end
  end

  defp write(line, member, writer) do
    # A copy, so that what is kept of it does not hold on to all that was read.
    case JSON.decode(:binary.copy(line)) do
      {:ok, %{} = entry} ->
        sub =
          for {block, key} <- entry |> FilePatch.mark() |> blocks(), reduce: member.sub do
            sub -> writer.block.(block, key, sub)
          end

        %{member | sub: sub, ran: ran(entry, member.ran)}

      _ ->
        member
    end
  end

  # The effort and speed of the latest reply, a line of which may leave out what another
  # said (upstream's `mergeWorkflowAgentMetadata`).
  defp ran(%{"type" => "assistant", "message" => %{} = message} = entry, ran) do
    if entry["isMeta"] == true or entry["isApiErrorMessage"] == true do
      ran
    else
      usage = if is_map(message["usage"]), do: message["usage"], else: %{}

      said =
        for {key, value} <- [effort: entry["effort"], speed: usage["speed"]],
            written?(value),
            into: %{},
            do: {key, value}

      same? = is_binary(message["id"]) and message["id"] == ran[:reply]
      Map.merge(if(same?, do: ran, else: %{reply: message["id"]}), said)
    end
  end

  defp ran(_entry, ran), do: ran

  # What a line of a transcript shows, each block under a key of its own that a second
  # reading gives again. A message's text on its own is the prompt, which the thread
  # opened with.
  defp blocks(
         %{"uuid" => uuid, "type" => type, "message" => %{"content" => [_ | _] = content}} = entry
       )
       when is_binary(uuid) and type in ["assistant", "user"] do
    for {%{} = block, index} <- Enum.with_index(content),
        entry["isMeta"] != true and shows?(type, block),
        do: {block, "#{uuid}:#{index}"}
  end

  defp blocks(_entry), do: []

  defp shows?("user", block),
    do: block["type"] == "tool_result" and is_binary(block["tool_use_id"])

  defp shows?(_, %{"type" => "text", "text" => text}), do: written?(text)
  # Claude keeps only the signature of some thinking.
  defp shows?(_, %{"type" => "thinking", "thinking" => text}), do: written?(text)

  defp shows?(_, %{"type" => "tool_use", "id" => id, "name" => name}),
    do: is_binary(id) and is_binary(name)

  defp shows?(_, _block), do: false

  defp written?(text), do: is_binary(text) and String.trim(text) != ""
end
