defmodule HalC2.StoreFailureTest do
  use ExUnit.Case, async: true

  alias HalC2.StoreFailure
  alias HalC2.Streams.Unrecorded
  alias HalC2.Test.BrokenDisk

  @moduletag :tmp_dir

  for {problem, advice} <- [
        cannot_open: "check free space and that its data folder is writable",
        full: "free disk space and try again",
        read_only: "make the data folder writable"
      ] do
    test "#{problem}: says what to do, and keeps SQLite's words for the explanation",
         %{tmp_dir: dir} do
      {:error, said} = error = BrokenDisk.error(unquote(problem), dir)
      raised = %MatchError{term: error}

      # As the store answers it, as a commit raises it, and as a caller of a stream or of
      # the store that stopped over it sees it exit.
      for reason <- [
            error,
            raised,
            Unrecorded.of(said),
            Unrecorded.of(raised),
            {{:badmatch, error}, []},
            {{raised, []}, {GenServer, :call, [self(), :state, 5_000]}}
          ] do
        assert %{"message" => message, "explanation" => explanation} = StoreFailure.told(reason)
        assert message =~ unquote(advice)
        assert message =~ "On the machine running the MC"
        refute message =~ in_words(said)
        assert explanation =~ message
        assert explanation =~ in_words(said)
        assert explanation =~ HalC2.Store.home_path()
      end
    end
  end

  defp in_words(:database_open_failed), do: "unable to open database file"
  defp in_words(said), do: said

  test "any other failure is left to its own words", %{tmp_dir: dir} do
    {:error, said} = BrokenDisk.error(:full, dir)

    assert StoreFailure.told(%MatchError{term: {:error, "database is locked"}}) == nil
    assert StoreFailure.told(%RuntimeError{message: said}) == nil
    assert StoreFailure.told(:shutdown) == nil

    # A message that quotes SQLite is in the call that failed, not why it did.
    call = {GenServer, :call, [self(), {:commit, :thread, [{"message", "m", %{"text" => said}}]}]}
    assert StoreFailure.told({:noproc, call}) == nil
  end
end
