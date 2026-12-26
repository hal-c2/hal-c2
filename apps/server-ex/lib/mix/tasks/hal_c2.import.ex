defmodule Mix.Tasks.HalC2.Import do
  @shortdoc "Imports a state.sqlite from an earlier install into this MC's store"
  @moduledoc """
  Imports the event log of an earlier HAL-C2 install into the MC's store.

      mix hal_c2.import PATH/TO/state.sqlite

  Threads an earlier install never migrated to orchestration v2 are imported from their
  version 1 events (`HalC2.Import.V1Thread`). An event whose payload cannot be read is
  left out and named, and one whose time cannot be read is kept with another and named
  (`HalC2.Import.V2`); the rest goes on.

  The source is opened read-only, but it must not be a database a running server has
  open for writing: snapshot it first with `VACUUM INTO` (see AGENTS.md, Test data).

  Stop the MC of the home first: the import refuses while one runs. `mix
  hal_c2.threads.import` brings threads into a running one.
  """

  use Mix.Task

  @impl true
  def run(args) do
    case Mix.Tasks.HalC2.Home.take_flags!(args) do
      [source] -> import_from(source)
      _ -> Mix.raise("usage: mix hal_c2.import PATH/TO/state.sqlite")
    end
  end

  defp import_from(source) do
    result =
      HalC2.StoreGuard.writing(HalC2.Store.home_path(), fn ->
        {_us, {:ok, _report}} =
          timed = :timer.tc(fn -> HalC2.Import.V2.run(Path.expand(source)) end)

        # An import that fails leaves this to the MC's next start.
        :ok = HalC2.Search.backfill()
        timed
      end)

    case result do
      {:refused, message} -> Mix.raise(message)
      {us, {:ok, report}} -> tell(report, us)
    end
  end

  defp tell(report, us) do
    Mix.shell().info("""
    Imported #{report.streams} streams in #{div(us, 1000)} ms into #{HalC2.Paths.data_dir()}
      events:  #{report.source_events} -> #{report.events}
      payload: #{mb(report.source_bytes)} MB -> #{mb(report.bytes)} MB
    """)

    for left_out <- report.unreadable do
      Mix.shell().error("Left out #{HalC2.Import.V2.describe(left_out)}")
    end

    for kept <- report.retimed do
      Mix.shell().error("Kept with another time #{HalC2.Import.V2.describe(kept)}")
    end
  end

  defp mb(bytes), do: Float.round(bytes / 1_048_576, 1)
end
