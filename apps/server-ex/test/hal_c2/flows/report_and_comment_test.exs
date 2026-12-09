defmodule HalC2.Flows.ReportAndCommentTest do
  use ExUnit.Case, async: false

  alias HalC2.Flows.Graph
  alias HalC2.Flows.Nodes.{AgentRun, GitHubComment}

  @moduletag :tmp_dir

  describe "an agent's report" do
    test "is the last JSON object in its answer, fenced or not" do
      assert AgentRun.report(~s({"verdict": "close"})) == %{"verdict" => "close"}

      assert AgentRun.report(~s(I looked.\n\n```json\n{"verdict": "keep", "why": {"a": 1}}\n```)) ==
               %{"verdict" => "keep", "why" => %{"a" => 1}}

      assert AgentRun.report(~s(First {"verdict": "no"} then {"verdict": "yes"})) ==
               %{"verdict" => "yes"}
    end

    test "is nil when the answer has none" do
      assert AgentRun.report("all good") == nil
      assert AgentRun.report("} backwards {") == nil
      assert AgentRun.report("[1, 2]") == nil
      assert AgentRun.report("{not json}") == nil
    end

    test "lacks the fields it is missing, null or blank" do
      report = %{"verdict" => "close", "why" => " ", "risk" => nil, "count" => 0}

      assert AgentRun.lacks(report, ~w(verdict why risk count score)) == ~w(why risk score)
      assert AgentRun.lacks(nil, ~w(verdict)) == ~w(verdict)
      assert AgentRun.lacks(report, []) == []
    end

    test "fields are a list of names" do
      assert AgentRun.validate(%{}) == :ok
      assert AgentRun.validate(%{"report" => ["verdict"]}) == :ok
      assert {:error, _} = AgentRun.validate(%{"report" => "verdict"})
      assert {:error, _} = AgentRun.validate(%{"report" => [1]})
    end
  end

  describe "a GitHub comment" do
    setup %{tmp_dir: dir} do
      log = Path.join(dir, "calls.jsonl")
      rules = Path.join(dir, "rules.json")

      File.write!(
        rules,
        JSON.encode!([
          %{
            "args" => ["repos/acme/app/issues/12/comments"],
            "stdout" => "https://github.com/acme/app/issues/12#c1\n"
          },
          %{
            "args" => ["repos/acme/app/issues/7/comments --hostname ghe.example.com"],
            "stdout" => "https://ghe.example.com/acme/app/pull/7#c2\n"
          },
          %{
            "args" => ["repos/acme/app/issues/13/comments"],
            "stderr" => "no such issue",
            "exit" => 1
          }
        ])
      )

      previous = Application.get_env(:hal_c2, :gh_command)
      Application.put_env(:hal_c2, :gh_command, Path.expand("../../support/fake_gh.py", __DIR__))
      System.put_env("FAKE_GH_RULES", rules)
      System.put_env("FAKE_GH_LOG", log)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :gh_command, previous),
          else: Application.delete_env(:hal_c2, :gh_command)

        System.delete_env("FAKE_GH_RULES")
        System.delete_env("FAKE_GH_LOG")
      end)

      %{log: log}
    end

    test "goes to the item's repository, with the text fed in over its own", %{log: log} do
      issue = %{"number" => 12, "repository" => "acme/app", "title" => "Crash"}
      config = %{"repository" => "other/repo", "comment" => "Seen {{title}}"}

      assert {:ok, %{"url" => "https://github.com/acme/app/issues/12#c1"}} =
               GitHubComment.run(%{"issue" => issue, "text" => "Fixed."}, config, %{})

      assert [{args, "Fixed."}] = calls(log)

      assert ["api", "repos/acme/app/issues/12/comments", "--hostname", "github.com" | rest] =
               args

      assert ["--method", "POST", "--input", "-"] -- rest == []
    end

    test "comments on a pull request wired to it as on an issue", %{log: log} do
      pull = %{"kind" => "pullRequest", "number" => 7, "repository" => "ghe.example.com/acme/app"}

      assert {:ok, %{"url" => "https://ghe.example.com/acme/app/pull/7#c2"}} =
               GitHubComment.run(%{"issue" => pull}, %{"comment" => "Reviewed {{number}}"}, %{})

      assert [{["api", "repos/acme/app/issues/7/comments" | _], "Reviewed 7"}] = calls(log)
      assert Graph.fits?("pullRequest", port_type()) and Graph.fits?("issue", port_type())
    end

    test "uses its own repository and comment for an item without them", %{log: log} do
      issue = %{"number" => 12, "title" => "Crash"}
      config = %{"repository" => "acme/app", "comment" => "Seen {{title}}"}

      assert {:ok, _} = GitHubComment.run(%{"issue" => issue}, config, %{})
      assert [{_, "Seen Crash"}] = calls(log)
    end

    test "says why it could not comment", %{log: log} do
      comment = %{"comment" => "Hi"}
      issue = %{"number" => 13, "repository" => "acme/app"}

      assert {:error, "GitHub did not take the comment: " <> _} =
               GitHubComment.run(%{"issue" => issue}, comment, %{})

      assert {:error, "The item to comment on has no number."} =
               GitHubComment.run(%{"issue" => %{"repository" => "acme/app"}}, comment, %{})

      assert {:error, "Choose the repository the item is in."} =
               GitHubComment.run(%{"issue" => %{"number" => 12}}, comment, %{})

      assert {:error, "Write the comment, or feed it in."} =
               GitHubComment.run(%{"issue" => issue}, %{}, %{})

      assert {:error, "Write the repository as owner/name or host/owner/name."} =
               GitHubComment.run(%{"issue" => %{issue | "repository" => "app"}}, comment, %{})

      assert [{["api", "repos/acme/app/issues/13/comments" | _], "Hi"}] = calls(log)
    end
  end

  defp calls(log) do
    for line <- String.split(File.read!(log), "\n", trim: true),
        call = JSON.decode!(line),
        do: {call["args"], JSON.decode!(call["stdin"])["body"]}
  end

  defp port_type do
    Enum.find_value(GitHubComment.spec()["inputs"], &(&1["id"] == "issue" && &1["type"]))
  end
end
