defmodule HalC2.Test.FakeBitbucketPull do
  @moduledoc """
  A Bitbucket Cloud with pull request 7 of `acme/shop`, which keeps what becomes of it. It
  answers over loopback HTTP as
  https://developer.atlassian.com/cloud/bitbucket/rest/api-group-pullrequests/ and
  https://developer.atlassian.com/cloud/bitbucket/rest/api-group-repositories/ say.
  """

  alias HalC2.Test.FakeHttp

  @head String.duplicate("a", 40)
  @repository "/2.0/repositories/acme/shop"
  @pull @repository <> "/pullrequests/7"
  # Where Bitbucket serves the patch, which the pull request's own `/diff` leads to.
  @patch @repository <> "/diff/acme/shop:aaaaaaaaaaaa%0Dbbbbbbbbbbbb"
  @permission "/2.0/user/workspaces/acme/permissions/repositories"

  @doc "The whole id of the commit the pull request is at."
  def head, do: @head

  @doc "The path below which everything about the pull request is."
  def pull, do: @pull

  @doc "The path the patch is served at, which is also the address the pull request names."
  def patch, do: @patch

  @doc """
  An answer of `text`, or of a page of `values` with the address of the page after it when
  there is one, for `routes`.
  """
  def text(text), do: &Plug.Conn.send_resp(&1, 200, text)

  def values(pages) do
    fn conn ->
      page = String.to_integer(Plug.Conn.Query.decode(conn.query_string)["page"] || "1")
      next = "https://api.bitbucket.org#{conn.request_path}?page=#{page + 1}"
      answer = %{"values" => Enum.at(pages, page - 1)}
      {200, if(page < length(pages), do: Map.put(answer, "next", next), else: answer)}
    end
  end

  @doc "The path of the lookup of what the account may do in the repository."
  def permission, do: @permission

  @doc """
  Starts it, with `pull` over the pull request's own fields and `routes`
  (`HalC2.Test.FakeHttp`) over its answers. Answers `%{base: url, log: log, pull: agent}`,
  `base` being what `HAL_C2_BITBUCKET_API_BASE_URL` takes.
  """
  def start(pull \\ %{}, routes \\ %{}) do
    {:ok, agent} = Agent.start_link(fn -> Map.merge(raw(), pull) end)

    {base, log} = FakeHttp.start(Map.merge(answers(agent), routes))
    %{base: base <> "/2.0", log: log, pull: agent}
  end

  @doc "The pull request as it is now."
  def now(%{pull: agent}), do: Agent.get(agent, & &1)

  @doc "Merges `fields` into the pull request."
  def change(%{pull: agent}, fields), do: Agent.update(agent, &Map.merge(&1, fields))

  @doc "What was posted, in order: `{path below the pull request, body}`."
  def posts(%{log: log}) do
    for %{"method" => "POST", "path" => path, "body" => body} <- FakeHttp.requests(log),
        do:
          {String.replace_prefix(path, @pull, ""),
           if(body == "", do: %{}, else: JSON.decode!(body))}
  end

  defp answers(agent) do
    %{
      @pull => fn _conn -> {200, Agent.get(agent, & &1)} end,
      (@pull <> "/merge") => fn _conn -> {200, become(agent, "MERGED")} end,
      (@pull <> "/decline") => fn _conn -> {200, become(agent, "DECLINED")} end,
      (@pull <> "/approve") => {200, %{"approved" => true}},
      (@pull <> "/request-changes") => {200, %{"state" => "changes_requested"}},
      (@pull <> "/comments") => fn
        %{method: "POST"} -> {201, %{"id" => 1}}
        _conn -> {200, %{"values" => []}}
      end,
      (@pull <> "/commits") => {200, %{"values" => []}},
      (@pull <> "/diff") => fn conn ->
        conn |> Plug.Conn.put_resp_header("location", @patch) |> Plug.Conn.send_resp(302, "")
      end,
      @patch => text(""),
      "/2.0/user" => {200, %{"uuid" => "{ada}", "username" => "ada"}},
      (@pull <> "/diffstat") =>
        {200,
         %{
           "values" => [
             %{"status" => "modified", "lines_added" => 3, "lines_removed" => 1},
             %{"status" => "added", "lines_added" => 4, "lines_removed" => 0}
           ]
         }},
      (@pull <> "/conflicts") => {200, %{"values" => []}},
      (@pull <> "/statuses") =>
        {200, %{"values" => [%{"key" => "ci", "name" => "Build", "state" => "SUCCESSFUL"}]}},
      (@repository <> "/commit/" <> short()) => {200, %{"hash" => @head}},
      @permission => {200, %{"values" => [%{"permission" => "write"}]}}
    }
  end

  defp become(agent, state) do
    Agent.get_and_update(agent, fn pull ->
      pull = Map.merge(pull, %{"state" => state, "closed_on" => "2030-01-03T10:00:00+00:00"})
      {pull, pull}
    end)
  end

  defp short, do: String.slice(@head, 0, 12)

  defp raw do
    %{
      "id" => 7,
      "title" => "Cart totals",
      "description" => "Adds them up.",
      "state" => "OPEN",
      "draft" => false,
      "created_on" => "2030-01-01T10:00:00+00:00",
      "updated_on" => "2030-01-02T10:00:00+00:00",
      "author" => %{"nickname" => "ada", "display_name" => "Ada"},
      "reviewers" => [%{"nickname" => "kim", "display_name" => "Kim"}],
      "links" => %{
        "html" => %{"href" => "https://bitbucket.org/acme/shop/pull-requests/7"},
        "diff" => %{"href" => "https://api.bitbucket.org" <> @patch <> "?from_pullrequest_id=7"}
      },
      "source" => %{
        "branch" => %{"name" => "cart"},
        "commit" => %{"hash" => short()},
        "repository" => %{"full_name" => "acme/shop"}
      },
      "destination" => %{
        "branch" => %{"name" => "main", "merge_strategies" => ["merge_commit", "squash"]}
      }
    }
  end
end
