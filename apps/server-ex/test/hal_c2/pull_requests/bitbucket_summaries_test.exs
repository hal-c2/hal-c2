defmodule HalC2.PullRequests.BitbucketSummariesTest do
  @moduledoc """
  What a Bitbucket link's snapshot is made of: the time a merge or decline is recorded,
  and a merge Bitbucket has not timed yet reading as still open.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Bitbucket
  alias HalC2.Test.FakeHttp

  @path "/2.0/repositories/Acme/Demo/pullrequests/5"

  defp serve(pull) do
    {base, _log} = FakeHttp.start(%{@path => {200, pull}})

    saved =
      for name <- ~w(HAL_C2_BITBUCKET_API_BASE_URL HAL_C2_BITBUCKET_ACCESS_TOKEN),
          do: {name, System.get_env(name)}

    System.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    System.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "token")

    on_exit(fn ->
      for {name, value} <- saved,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)
  end

  defp raw(state, extra \\ %{}) do
    Map.merge(
      %{
        "id" => 5,
        "title" => "Fix",
        "state" => state,
        "updated_on" => "2030-01-01T10:00:00.123456+02:00",
        "links" => %{"html" => %{"href" => "https://bitbucket.org/acme/demo/pull-requests/5"}},
        "source" => %{"branch" => %{"name" => "fix"}},
        "destination" => %{"branch" => %{"name" => "main"}}
      },
      extra
    )
  end

  defp read(pull) do
    serve(pull)
    Bitbucket.summaries([{"Acme/Demo", 5}])[{"acme/demo", 5}]
  end

  test "a merge is timed by updated_on once it has a merge commit" do
    assert %{"state" => "merged", "mergedAt" => "2030-01-01T08:00:00.123456Z", "closedAt" => nil} =
             read(raw("MERGED", %{"merge_commit" => %{"hash" => "abc"}}))
  end

  test "a merge with no merge commit yet is still open, so it is read again" do
    assert %{"state" => "open", "mergedAt" => nil} = read(raw("MERGED"))
  end

  test "a declined or superseded pull request is closed at updated_on" do
    for state <- ~w(DECLINED SUPERSEDED) do
      assert %{"state" => "closed", "closedAt" => "2030-01-01T08:00:00.123456Z"} =
               read(raw(state))
    end
  end

  test "a pull request Bitbucket does not answer is an error, not a state" do
    serve(raw("OPEN"))
    assert %{{"acme/demo", 6} => {:error, :unreadable}} = Bitbucket.summaries([{"acme/demo", 6}])
  end
end
