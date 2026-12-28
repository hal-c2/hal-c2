defmodule HalC2.PullRequests.BitbucketSummariesTest do
  @moduledoc """
  What a Bitbucket link's snapshot is made of: the time Bitbucket recorded a merge or
  decline (`closed_on`, never `updated_on`), a merge it has not timed yet, and a
  refusal.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Bitbucket
  alias HalC2.SourceControl.ChangeRequests
  alias HalC2.Test.FakeHttp

  @path "/2.0/repositories/Acme/Demo/pullrequests/5"

  defp serve(pull), do: answer({200, pull})

  defp answer(reply, path \\ @path) do
    {base, log} = FakeHttp.start(%{path => reply})

    saved =
      for name <- ~w(HAL_C2_BITBUCKET_API_BASE_URL HAL_C2_BITBUCKET_ACCESS_TOKEN),
          do: {name, System.get_env(name)}

    System.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    System.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "token")

    on_exit(fn ->
      for {name, value} <- saved,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    log
  end

  defp raw(state, extra \\ %{}) do
    Map.merge(
      %{
        "id" => 5,
        "title" => "Fix",
        "state" => state,
        "updated_on" => "2030-01-02T10:00:00+00:00",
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

  @closed_on "2030-01-01T10:00:00.123456+02:00"
  @recorded "2030-01-01T08:00:00.123456Z"

  test "Bitbucket is asked for closed_on, which it leaves out unless asked" do
    log = serve(raw("OPEN"))
    Bitbucket.summaries([{"Acme/Demo", 5}])
    assert [%{"query" => "fields=%2Bclosed_on"}] = FakeHttp.requests(log)
  end

  test "a branch pushed to a fork is looked up as the fork's, in the repository it is for" do
    log = answer({200, %{"values" => []}}, "/2.0/repositories/acme/demo/pullrequests")
    remote = %{kind: "bitbucket", host: "bitbucket.org", repository: "acme/demo"}
    fork = %{cross?: true, repository: "Kim/Demo"}

    for opts <- [[], [head: fork]],
        do: ChangeRequests.for_branch(nil, remote, "tax", opts)

    assert [own, forks] =
             for(%{"query" => query} <- FakeHttp.requests(log), do: URI.decode_query(query)["q"])

    assert own =~ ~s(source.repository.full_name = "acme/demo")
    assert forks =~ ~s(source.repository.full_name = "kim/demo")
  end

  test "a merge is timed by closed_on, not by a later update" do
    assert %{"state" => "merged", "mergedAt" => @recorded, "closedAt" => nil} =
             read(raw("MERGED", %{"closed_on" => @closed_on}))
  end

  test "a merge Bitbucket has not timed yet is merged with no merge time" do
    assert %{"state" => "merged", "mergedAt" => nil} = read(raw("MERGED"))
  end

  test "a declined or superseded pull request is closed at closed_on" do
    for state <- ~w(DECLINED SUPERSEDED) do
      assert %{"state" => "closed", "closedAt" => @recorded, "mergedAt" => nil} =
               read(raw(state, %{"closed_on" => @closed_on}))
    end
  end

  test "an open pull request has no terminal time" do
    assert %{"state" => "open", "mergedAt" => nil, "closedAt" => nil} = read(raw("OPEN"))
  end

  test "a pull request in a repository Bitbucket keeps from this account is refused" do
    answer({403, %{"type" => "error", "error" => %{"message" => "Access denied."}}})

    assert %{{"acme/demo", 5} => {:error, {:forbidden, said}}} =
             Bitbucket.summaries([{"Acme/Demo", 5}])

    assert said == "Acme/Demo#5: Bitbucket refused this account access: Access denied."
  end

  # The sync reads one it does not have less often, and one it could not read again at the
  # next sweep.
  test "a missing pull request is told apart from an outage and from refused credentials" do
    for {status, reason} <- [{404, :not_found}, {401, :unreadable}, {503, :unreadable}] do
      answer({status, %{"type" => "error", "error" => %{"message" => "No."}}})

      assert Bitbucket.summaries([{"Acme/Demo", 5}]) == %{{"acme/demo", 5} => {:error, reason}}
    end
  end

  test "a pull request Bitbucket does not answer is an error, not a state" do
    serve(raw("OPEN"))
    assert %{{"acme/demo", 6} => {:error, :not_found}} = Bitbucket.summaries([{"acme/demo", 6}])
  end
end
