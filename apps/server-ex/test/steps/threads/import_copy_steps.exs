defmodule HalC2.Steps.Threads.ImportCopy do
  @moduledoc """
  Steps for the copy an import from a file makes of the data it is about to change
  (`features/threads/moving-between-machines.feature`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Store
  alias HalC2.Test.Machines
  alias HalC2.Test.Mc.World

  step "the user is told where the copy of {string}'s data from before the import was kept",
       %{args: [machine]} = context do
    assert {:ok, %{notes: notes}} = context.imported

    assert [[_, copy]] =
             for(
               note <- notes,
               found = Regex.run(~r/^A copy of this machine's data .* is at (.+)\.$/, note),
               do: found
             )

    # The machine's own data, whole, as it was before the imported thread came.
    store = Machines.on(context, machine, Store, :path, [])
    imported = World.thread_id(context, "Alpha")
    now = Store.list_streams(store)
    assert Enum.any?(now, &(&1.id == imported))
    kept = Store.list_streams(copy)
    assert kept != []
    assert kept == Enum.reject(now, &(&1.id == imported))
    assert Store.meta(copy, "store_id") == Store.meta(store, "store_id")

    Map.merge(context, %{import_copy: copy, imported_store: store})
  end

  step "only the owner can read the copy", context do
    owner = File.stat!(context.imported_store).uid

    for path <- [context.import_copy, Path.dirname(context.import_copy)] do
      stat = File.stat!(path)
      assert Bitwise.band(stat.mode, 0o077) == 0
      assert stat.uid == owner
    end

    context
  end
end
