defmodule HalC2Plugins.Maintenance.AfterReport do
  @moduledoc """
  What a run's branch got between its report and its pull request, read from git in
  the caller, never in the plugin's server. `Report.described/2` puts it in words.
  """

  alias HalC2Plugins.Maintenance.Report

  # An agent waits on its report's answer, so a git that hangs is given up on.
  @report_timeout 10_000

  @type since :: :none | {:commits, [{String.t(), String.t()}]} | :rewritten | :unknown

  @doc "The commit `branch` is at in the worktree at `path`."
  @spec tip(Path.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def tip(path, branch), do: git(path, ["rev-parse", "--verify", "refs/heads/#{branch}^{commit}"])

  @doc """
  The commit to keep with a report made now, or nil when git does not say in time:
  a report is never refused for it.
  """
  @spec reported_at(Path.t(), String.t()) :: String.t() | nil
  def reported_at(path, branch) do
    case HalC2.Git.bounded(@report_timeout, fn -> tip(path, branch) end) do
      {:ok, {:ok, commit}} -> commit
      _ -> nil
    end
  end

  @doc """
  What came between the commit a report was made at and `tip`: the commits, oldest
  first, as `{short id, subject}`; `:rewritten` when `tip` no longer has the reported
  commit behind it; `:unknown` when no commit was kept with the report, or git does
  not say. Commits `base` has too, as after merging it in, are not the pull request's
  and are left out.
  """
  @spec since(Path.t(), String.t() | nil, String.t(), String.t()) :: since
  def since(_path, nil, _tip, _base), do: :unknown
  def since(_path, tip, tip, _base), do: :none

  def since(path, reported, tip, base) do
    # `tip` has the reported commit behind it when `tip` reaches all that it reaches.
    with {:ok, "0"} <- git(path, ["rev-list", "--count", "#{tip}..#{reported}"]),
         {:ok, log} <-
           git(path, [
             "log",
             "--no-show-signature",
             "--topo-order",
             "--reverse",
             "--format=%h %s",
             "#{reported}..#{tip}",
             "^#{base}"
           ]) do
      case String.split(log, "\n", trim: true) do
        [] -> :none
        lines -> {:commits, Enum.map(lines, &commit/1)}
      end
    else
      {:ok, _count} -> :rewritten
      {:error, _message} -> :unknown
    end
  end

  defp commit(line) do
    [id | subject] = String.split(line, " ", parts: 2)
    {id, Enum.join(subject)}
  end

  defp git(cwd, args) do
    case HalC2.Git.run(cwd, args) do
      {:ok, %{status: 0, out: out}} ->
        {:ok, String.trim_trailing(out, "\n")}

      {:ok, %{err: err}} ->
        {:error, "git #{hd(args)} failed: " <> Report.redact(String.trim(err))}

      {:error, reason} ->
        {:error, "git #{hd(args)} failed: " <> reason}
    end
  end
end
