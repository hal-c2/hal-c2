for {module, file} <- [
      {HalC2Plugins.Maintenance.Report, "report"},
      {HalC2Plugins.Maintenance.Runs, "runs"},
      {HalC2Plugins.Maintenance.AfterReport, "after_report"}
    ],
    not Code.ensure_loaded?(module),
    do: Code.require_file("../../../../plugins/maintenance/mc/#{file}.ex", __DIR__)

defmodule HalC2.MaintenanceAfterReportTest do
  @moduledoc """
  What a maintenance pull request says of the commits its branch got after its report:
  `HalC2Plugins.Maintenance.AfterReport` reads them from real repositories, and
  `Report.described/2` puts them above the report.
  """
  use ExUnit.Case, async: true

  alias HalC2Plugins.Maintenance.{AfterReport, Report, Runs}

  @moduletag :tmp_dir
  @branch "maintenance/2026-12-23"
  @body "Maintenance of acme/api.\n\n## Gate\n\n`npm test`: passed"

  setup %{tmp_dir: dir} do
    git!(dir, ~w(init -q -b main))
    commit!(dir, "Start")
    git!(dir, ["checkout", "-q", "-b", @branch])
    commit!(dir, "chore(deps): bump lodash")
    %{dir: dir, reported: AfterReport.reported_at(dir, @branch)}
  end

  test "the commit kept with a report is its branch's, whatever is checked out", c do
    assert c.reported == git!(c.dir, ["rev-parse", @branch])
    git!(c.dir, ~w(checkout -q main))
    assert AfterReport.reported_at(c.dir, @branch) == c.reported
  end

  test "a report is kept without a commit when git does not say", c do
    assert AfterReport.reported_at(c.dir, "maintenance/gone") == nil
    assert AfterReport.reported_at(Path.join(c.dir, "gone"), @branch) == nil
  end

  test "a branch that did not move leaves the description as the report", c do
    assert since(c) == :none
    assert Report.described(@body, :none) == @body
  end

  test "commits made after the report are named, oldest first", c do
    first = commit!(c.dir, "chore: one")
    second = commit!(c.dir, "chore: two")
    assert since(c) == {:commits, [{first, "chore: one"}, {second, "chore: two"}]}

    assert Report.described(@body, since(c)) ==
             "These commits came after the report below, and the report's checks did not cover them:" <>
               "\n\n- #{first} `chore: one`\n- #{second} `chore: two`\n\n" <> @body
  end

  test "five commits are named, and the rest counted", c do
    for n <- 1..5, do: commit!(c.dir, "chore: #{n}")
    five = Report.described(@body, since(c))
    assert five =~ "`chore: 5`\n\n" <> @body
    refute five =~ "more"

    for n <- 6..7, do: commit!(c.dir, "chore: #{n}")
    seven = Report.described(@body, since(c))
    assert seven =~ "`chore: 5`\n- and 2 more\n\n" <> @body
    refute seven =~ "chore: 6"
  end

  test "merging the base in names the merge, not the base's own commits", c do
    git!(c.dir, ~w(checkout -q main))
    commit!(c.dir, "feat: someone else's")
    git!(c.dir, ["checkout", "-q", @branch])
    git!(c.dir, ~w(merge -q --no-ff -m) ++ ["Merge main", "main"])

    assert {:commits, [{_id, "Merge main"}]} = since(c)
  end

  test "an amended, rebased or reset branch was rewritten", c do
    git!(c.dir, ~w(commit -q --amend -m) ++ ["chore(deps): amended"])
    assert since(c) == :rewritten

    git!(c.dir, ["reset", "-q", "--hard", c.reported])
    git!(c.dir, ~w(checkout -q main))
    commit!(c.dir, "feat: someone else's")
    git!(c.dir, ["checkout", "-q", @branch])
    git!(c.dir, ~w(rebase -q main))
    assert since(c) == :rewritten

    git!(c.dir, ["reset", "-q", "--hard", c.reported <> "~1"])
    assert since(c) == :rewritten

    assert Report.described(@body, :rewritten) =~ ~r/\A[^\n]*was rewritten after the report below/
    assert String.ends_with?(Report.described(@body, :rewritten), "\n\n" <> @body)
  end

  test "no kept commit, or one git no longer has, is never taken for no change", c do
    tip = git!(c.dir, ["rev-parse", @branch])
    assert AfterReport.since(c.dir, nil, tip, "main") == :unknown
    assert AfterReport.since(c.dir, String.duplicate("1", 40), tip, "main") == :unknown
    assert Report.described(@body, :unknown) =~ ~r/\AHAL-C2 could not tell whether [^\n]+\n\n/
  end

  test "a subject is redacted, and is only text on the pull request", c do
    token = "ghp_" <> String.duplicate("a1", 18)

    for {subject, shown} <- [
          {"fixes #12 for @octocat ![x](http://x.test)",
           "`fixes #12 for @octocat ![x](http://x.test)`"},
          {"use #{token} here", "`use [redacted] here`"},
          {"end ` the ``` span", "```` end ` the ``` span ````"},
          {"`quoted`", "`` `quoted` ``"},
          {"tab\there", "`tab here`"}
        ] do
      id = commit!(c.dir, subject)
      described = Report.described(@body, since(c))
      assert described =~ "\n- #{id} #{shown}\n\n" <> @body
      git!(c.dir, ["reset", "-q", "--hard", c.reported])
    end
  end

  test "a subject cannot leave its line, hide a token or run on" do
    line = fn subject ->
      ["" <> _intro, "- abc1234" <> shown, @body] =
        String.split(Report.described(@body, {:commits, [{"abc1234", subject}]}), "\n\n",
          parts: 3
        )

      shown
    end

    # A zero-width space splits the token, and an override turns the text around.
    assert line.("ghp_\u200B" <> String.duplicate("a", 36)) == " `[redacted]`"
    assert line.("a\u202Eb\u2028c\r\u0085d") == " `ab c d`"
    assert line.(<<"bad ", 0xFF, " byte">>) == " `bad \uFFFD byte`"
    assert line.(" \t ") == ""
    assert line.(String.duplicate("x", 300)) == " `#{String.duplicate("x", 200)}…`"
  end

  test "a second report keeps its own commit, and none when git did not say" do
    run = %{"status" => "running", "mode" => "fix"}
    report = &Runs.reported(&1, %{}, 1, "body", "draft", &2)

    assert {:ok, %{"reportCommit" => "one"} = run} = report.(run, "one")
    waiting = Map.put(run, "uncommitted", true)
    assert {:ok, %{"reportCommit" => "two"}} = report.(waiting, "two")
    assert {:ok, %{"reportCommit" => nil}} = report.(waiting, nil)
  end

  defp since(c) do
    {:ok, tip} = AfterReport.tip(c.dir, @branch)
    AfterReport.since(c.dir, c.reported, tip, "main")
  end

  # Commits a file of its own, and answers with the commit's short id.
  defp commit!(dir, subject) do
    File.write!(Path.join(dir, "#{System.unique_integer([:positive])}.txt"), subject)
    git!(dir, ~w(add -A))
    git!(dir, ["commit", "-q", "-m", subject])
    git!(dir, ~w(rev-parse --short HEAD))
  end

  defp git!(dir, args) do
    identity = ~w(-c user.name=Test -c user.email=test@example.com)
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {out, 0} = System.cmd("git", identity ++ args, cd: dir, env: env, stderr_to_stdout: true)
    String.trim(out)
  end
end
