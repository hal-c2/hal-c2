defmodule HalC2.UpgradeRetryPropTest do
  @moduledoc """
  `HalC2.Upgrade.Source.fetch/2` against a release location that answers each file of a
  release with any run of statuses: a file whose gateway is away is asked for up to twice
  more, any other answer is final, and the update is unpacked exactly when all its files
  came. What failed is said, and leaves no archive for the next fetch to trust.
  """
  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Test.ReleaseHost
  alias HalC2.Upgrade
  alias HalC2.Upgrade.Source

  @platform "darwin-arm64"
  @version "2.0.0"
  @archive "hal-c2-mc-2.0.0-darwin-arm64.tar.gz"
  # In the order they are asked for.
  @files [@archive <> ".sha256", @archive <> ".minisig", @archive]
  @away [502, 503, 504]

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # `HAL_C2_UPGRADE_URL` would win over the host of the test.
    url = System.get_env("HAL_C2_UPGRADE_URL")
    System.delete_env("HAL_C2_UPGRADE_URL")
    on_exit(fn -> if url, do: System.put_env("HAL_C2_UPGRADE_URL", url) end)
    ReleaseHost.put(:home, dir)

    archive = Path.join(dir, "bundle.tar.gz")
    manifest = JSON.encode!(%{"version" => @version, "marker" => "whole"})
    entry = {~c"releases/#{@version}/upgrade.json", manifest}
    :ok = :erl_tar.create(String.to_charlist(archive), [entry], [:compressed])

    answers = :ets.new(:answers, [:public])
    ReleaseHost.put(:upgrade_retry_ms, [0, 0])

    ReleaseHost.start(archive, @archive, fn name, _count ->
      [{_, [answer | rest]}] = :ets.lookup(answers, name)
      :ets.insert(answers, {name, rest})
      :ets.insert(answers, {:asked, :ets.lookup_element(answers, :asked, 2) ++ [name]})
      answer
    end)

    %{answers: answers}
  end

  property "an update comes exactly when each of its files does within three asks",
           [numtests: HalC2.Prop.numtests(60)],
           %{answers: answers, tmp_dir: dir} do
    forall runs <- vector(3, vector(3, answer())) do
      # Each case has a cache of its own.
      home = Path.join(dir, "case-#{System.unique_integer([:positive])}")
      Application.put_env(:hal_c2, :home, home)
      runs = Enum.zip(@files, runs)
      :ets.insert(answers, [{:asked, []} | runs])
      got = Source.fetch(@version, @platform)
      asked = :ets.lookup_element(answers, :asked, 2)
      left = Path.wildcard(Path.join(Source.cache_dir(@version), "*.tar.gz"))

      right =
        case {expected(runs), got} do
          {{:ok, asks}, {:ok, unpacked}} ->
            asked == asks and Upgrade.manifest(unpacked)["marker"] == "whole"

          {{:failed, file, asks}, {:error, %{"reason" => reason}}} ->
            asked == asks and reason =~ file and left == []

          _ ->
            false
        end

      right
      |> when_fail(IO.inspect({runs, got, asked, left}, label: "runs, got, asked, left"))
      |> aggregate([elem(expected(runs), 0)])
    end
  end

  # Files mostly come, or few runs would reach the archive.
  defp answer, do: frequency([{5, :ok}, {4, oneof(@away)}, {1, oneof([404, 403, 500])}])

  # The files asked for, in order, until one fails.
  defp expected(runs) do
    Enum.reduce_while(runs, {:ok, []}, fn {file, answers}, {:ok, asks} ->
      tries = Enum.find_index(answers, &(&1 not in @away)) || 2
      asks = asks ++ List.duplicate(file, tries + 1)

      if Enum.at(answers, tries) == :ok,
        do: {:cont, {:ok, asks}},
        else: {:halt, {:failed, file, asks}}
    end)
  end
end
