defmodule HalC2.PullRequests.IdentitiesTest do
  @moduledoc """
  `HalC2.PullRequests.Identities` holds what each key's read answered, however the reads
  for different keys overlap.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Identities

  setup do
    Identities.forget()
    on_exit(&Identities.forget/0)
  end

  test "reads for different keys that answer at once are all held" do
    test = self()
    keys = Enum.map(1..8, &"repository-#{&1}")

    # Every read starts before any answers, so each began from the same empty cache.
    tasks =
      for key <- keys do
        Task.async(fn ->
          Identities.believed("azure-default-branch", "azure-devops", key, fn ->
            send(test, {:reading, self()})
            receive do: (:answer -> {:ok, "branch of #{key}"})
          end)
        end)
      end

    readers = for _ <- keys, do: receive(do: ({:reading, reader} -> reader))
    Enum.each(readers, &send(&1, :answer))
    Task.await_many(tasks)

    for key <- keys do
      assert Identities.held("azure-default-branch", "azure-devops", key) ==
               {:ok, "branch of #{key}"}
    end
  end

  test "a held answer is given without reading again, and a failed read is not held" do
    assert {:ok, "octocat"} =
             Identities.believed("github", "github.com", "c", fn -> {:ok, "octocat"} end)

    assert {:ok, "octocat"} =
             Identities.believed("github", "github.com", "c", fn -> raise "read" end)

    assert {:error, :down} =
             Identities.believed("gitlab", "gitlab.com", "c", fn -> {:error, :down} end)

    assert Identities.held("gitlab", "gitlab.com", "c") == :miss
  end
end
