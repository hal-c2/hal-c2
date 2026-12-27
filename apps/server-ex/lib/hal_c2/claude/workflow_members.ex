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
  """

  alias HalC2.{AgentSandbox, AgentSessions}
  alias HalC2.Claude.{FileTail, Provider}
  alias HalC2.Orchestration.NativeSubagent

  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/
  @states %{
    "queued" => "pending",
    "start" => "running",
    "done" => "completed",
    "error" => "failed"
  }
  @ended ~w(completed failed)

  @type writer :: %{block: (map, String.t(), map -> map), cut: (map -> map)}

  @doc "The workflow the subagent `sub` runs, started in the turn `ids`; its members are `sub`'s."
  def new(ids, sub) do
    %{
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
  The workflow with its members' transcripts in `dir`, as Claude named it. They are read
  only while that is in `projects`, where Claude keeps its transcripts.
  """
  def transcripts(workflow, dir, projects), do: %{workflow | dir: dir, projects: projects}

  @doc """
  Takes in the `workflow_progress` of a progress report, starting the members it is the
  first to name. Also gives the members it says ended, as `{index, attempt}`, for
  `settle/4`.
  """
  def heard(workflow, entries, writer) do
    Enum.reduce(entries, {workflow, []}, fn entry, {workflow, ended} ->
      with {index, said} <- said(entry),
           was = workflow.members[index],
           %{} = member <- member(workflow, index, was, said, writer) do
        new? = was == nil or {was.attempt, was.ended} != {member.attempt, member.ended}
        ended = if member.ended && new?, do: [{index, member.attempt} | ended], else: ended
        {put_in(workflow.members[index], member), ended}
      else
        _ -> {workflow, ended}
      end
    end)
  end

  # What an entry says of a member. Claude says `start` once it is scheduled; it runs only
  # from its `startedAt` (upstream's `parseAgent`).
  defp said(%{"type" => "workflow_agent", "index" => index, "label" => label} = entry)
       when is_integer(index) and index >= 0 and is_binary(label) and label != "" do
    state =
      if entry["state"] == "start" and not is_integer(entry["startedAt"]),
        do: "pending",
        else: Map.get(@states, entry["state"], "running")

    fields =
      for {key, name} <- [
            agent: "agentId",
            model: "model",
            prompt: "promptPreview",
            result: "resultPreview"
          ],
          value = entry[name],
          is_binary(value) and value != "",
          into: %{title: label},
          do: {key, value}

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
        "model" => model && Provider.slug(model, workflow.ids.instance)
      })

    if said.state == "pending", do: NativeSubagent.show(sub, "pending")

    %{
      sub: sub,
      state: said.state,
      attempt: said.attempt || 1,
      fields: said.fields,
      tail: nil,
      # How it ended, and whether its thread shows that yet (`settle/4`).
      ended: if(said.state in @ended, do: said.state),
      done: false
    }
  end

  defp member(workflow, _index, was, said, writer) do
    attempt = said.attempt || was.attempt

    cond do
      attempt < was.attempt ->
        nil

      attempt > was.attempt ->
        again(workflow, %{was | attempt: attempt}, said, writer)

      # A late report of the same attempt only adds what was not known.
      was.state in @ended or (was.state == "running" and said.state == "pending") ->
        described(was, Map.merge(said.fields, was.fields), workflow)

      true ->
        was |> described(Map.merge(was.fields, said.fields), workflow) |> shown(said.state)
    end
  end

  # Claude runs the member again: the same subagent, whose thread goes on. What the last
  # try left open ended with it.
  defp again(workflow, was, said, writer) do
    sub =
      if was.done do
        state = HalC2.Streams.state(was.sub.thread)
        entity = HalC2.StreamState.fetch(state, "subagent", was.sub.id)
        if entity, do: NativeSubagent.resume(workflow.ids, entity, nil), else: was.sub
      else
        writer.cut.(read(workflow, was, writer).sub)
      end

    # Its result is the last try's.
    fields = Map.merge(Map.delete(was.fields, :result), said.fields)
    was = %{was | sub: sub, state: "running", ended: nil, done: false}
    was |> described(fields, workflow) |> shown(said.state)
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

  defp shown(%{state: state} = member, state), do: member
  defp shown(member, state) when state in @ended, do: %{member | state: state, ended: state}

  defp shown(member, state) do
    NativeSubagent.show(member.sub, state)
    %{member | state: state}
  end

  @doc "Writes what each member at work did since the last look into its thread."
  def look(workflow, writer) do
    members =
      Map.new(workflow.members, fn {index, member} ->
        {index, if(member.done, do: member, else: read(workflow, member, writer))}
      end)

    %{workflow | members: members}
  end

  @doc """
  Ends member `index` as Claude said try `attempt` of it did, after a last look: a call
  still open was cut short. A member running again since is left alone.
  """
  def settle(workflow, index, attempt, writer) do
    case workflow.members[index] do
      %{done: false, attempt: ^attempt, ended: status} = member when status != nil ->
        put_in(workflow.members[index], finish(workflow, member, status, writer))

      _ ->
        workflow
    end
  end

  @doc """
  The workflow ended as `status`, and with it the members that had not. Gives those now to
  be settled, as `heard/3` does.
  """
  def ended(workflow, status) do
    members =
      Map.new(workflow.members, fn {index, member} ->
        {index, if(member.ended, do: member, else: %{member | ended: status})}
      end)

    ending = for {index, was} <- workflow.members, was.ended == nil, do: {index, was.attempt}
    {%{workflow | members: members}, ending}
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

    %{member | sub: NativeSubagent.finish(sub, status, result), done: true}
  end

  defp read(workflow, member, writer) do
    case member.tail || transcript(workflow, member.fields[:agent]) do
      nil ->
        member

      tail ->
        if inside?(Path.dirname(tail.path), workflow.projects),
          do: drain(%{member | tail: tail}, writer),
          else: member
    end
  end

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
        drain(%{member | tail: tail, sub: write(lines, member.sub, writer)}, writer)
    end
  end

  defp write(lines, sub, writer) do
    for line <- lines, {block, key} <- blocks(line), reduce: sub do
      sub -> writer.block.(block, key, sub)
    end
  end

  # What a line of a transcript shows, each block under a key of its own that a second
  # reading gives again. A message's text on its own is the prompt, which the thread
  # opened with.
  defp blocks(line) do
    # A copy, so that what is kept of it does not hold on to all that was read.
    case JSON.decode(:binary.copy(line)) do
      {:ok,
       %{"uuid" => uuid, "type" => type, "message" => %{"content" => [_ | _] = content}} = entry}
      when is_binary(uuid) and type in ["assistant", "user"] ->
        for {%{} = block, index} <- Enum.with_index(content),
            entry["isMeta"] != true and shows?(type, block),
            do: {block, "#{uuid}:#{index}"}

      _ ->
        []
    end
  end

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
