defmodule HalC2.Acp.GrokSkills do
  @moduledoc """
  The skills Grok offers in a folder, as `grok inspect --json` lists them there (upstream's
  `GrokSkills.ts`). Grok's own list honours its skill settings and holds the skills of its
  plugins, which a scan of the skill folders would miss.

  A read takes up to four seconds, so it belongs in a process of its own
  (`HalC2.SkillScans`); a turn uses only what was read before (`command/4`).
  """

  alias HalC2.Acp

  @timeout_ms 4_000

  @doc """
  Reads the skills Grok offers in `cwd`, in the project's agent sandbox, and keeps them as
  that folder's snapshot on instance `id`'s entry. A read that fails keeps the snapshot the
  folder had: `{:error, detail}` names the step that failed and the folder, and nothing
  Grok wrote.
  """
  @spec refresh_workspace(String.t(), String.t()) :: :ok | {:error, String.t()}
  def refresh_workspace(id, cwd) do
    read = Acp.workspace_read(id)

    with {_, _} = grok <- Acp.grok_program(id), {:ok, skills} <- probe(grok, id, cwd) do
      snapshot = %{
        "checkedAt" => HalC2.Orchestration.Entities.now(),
        "slashCommands" => [],
        "skills" => skills
      }

      case Acp.put_workspace(id, cwd, snapshot, read) do
        :ok -> HalC2.Settings.notify_providers()
        :superseded -> :ok
        :dropped -> {:error, "The instance was removed while its skills were read."}
      end
    else
      nil -> :ok
      {:error, _detail} = error -> error
    end
  end

  @doc """
  `text` as Grok takes it: a message that starts by naming one of instance `id`'s skills
  as `$name` starts with Grok's own command, `/name`, the only place Grok reads one. The
  skills are the ones last read in `cwd`, or in its project's folder when `cwd` was never
  read (a new worktree), without those the user cannot start. Anything else is left as
  written: a turn never waits for a read.
  """
  @spec command(String.t(), String.t(), String.t(), String.t() | nil) :: String.t()
  def command(text, id, cwd, project_id) do
    with [mention, name] <- Regex.run(~r/\A\s*\p{Sc}(\S+)/u, text),
         snapshots = Map.new(Acp.workspaces(id), &{&1["cwd"], &1["skills"]}),
         skills when is_list(skills) <- snapshots[cwd] || snapshots[workspace(project_id)],
         true <- Enum.any?(skills, &(&1["name"] == name and &1["enabled"])) do
      "/" <> name <> String.replace_prefix(text, mention, "")
    else
      _ -> text
    end
  end

  defp workspace(nil), do: nil

  defp workspace(project_id) do
    with {"project", row} <- HalC2.Shell.row(node(), project_id), do: row["workspaceRoot"]
  end

  defp probe({program, env}, id, cwd) do
    env = env ++ HalC2.Subprocess.Env.probe_vars()
    timeout = HalC2.ProbeTimeout.ms("grok", id, @timeout_ms)

    with {:ok, contain} <- HalC2.AgentSandbox.outside_turn(id, cwd),
         {:ok, [program | args], env} <-
           HalC2.AgentSandbox.launch([program, "inspect", "--json"], env, contain) do
      case HalC2.Command.run(program, args, cd: cwd, env: env, input: "", timeout: timeout) do
        {:ok, %{code: 0, stdout: out}} ->
          decode(out, cwd)

        {:ok, %{code: code}} ->
          failed(cwd, "exited with code #{code}")

        {:error, {:timed_out, _}} ->
          failed(cwd, "did not answer within #{div(timeout, 1000)} seconds")

        {:error, {:output_limit, _}} ->
          failed(cwd, "wrote too much")

        {:error, {:not_started, _}} ->
          failed(cwd, "could not start")
      end
    end
  end

  defp failed(cwd, step),
    do: {:error, "Could not read Grok's skills for '#{cwd}': `grok inspect --json` #{step}."}

  # The last skill of a name is the one listed, and one without a name or a file is not.
  defp decode(out, cwd) do
    case JSON.decode(out) do
      {:ok, %{"skills" => skills}} when is_list(skills) ->
        found = for %{} = skill <- skills, %{} = read <- [skill(skill)], do: {read["name"], read}
        {:ok, found |> Map.new() |> Map.values() |> Enum.sort_by(& &1["name"])}

      _ ->
        failed(cwd, "gave an answer that is not a list of skills")
    end
  end

  defp skill(skill) do
    source = if is_map(skill["source"]), do: skill["source"], else: %{}

    with name when name != nil <- text(skill["name"]),
         path when path != nil <- text(source["path"]) do
      optional = %{"scope" => text(source["type"]), "description" => text(skill["description"])}

      optional
      |> Map.reject(fn {_field, value} -> value == nil end)
      |> Map.merge(%{
        "name" => name,
        "path" => path,
        "enabled" => skill["userInvocable"] != false
      })
    end
  end

  defp text(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed != "", do: trimmed
  end

  defp text(_value), do: nil
end
