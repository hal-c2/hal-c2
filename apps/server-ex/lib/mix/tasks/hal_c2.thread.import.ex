defmodule Mix.Tasks.HalC2.Thread.Import do
  @shortdoc "Imports a thread from a file another machine exported"
  @moduledoc """
  Imports a thread written by `mix hal_c2.thread.export` (or a version 1 thread archive
  from an earlier install) into a project on this machine.

      mix hal_c2.thread.import FILE [--project PROJECT]

  Without `--project` the thread goes into the one project that is a checkout of the
  same repository. Nothing is written unless the whole file checks out, and an import
  that fails part way removes the files it copied. A copy of the home's database from
  before the import is kept beside it, in place of the one an earlier import kept.

  Stop the MC of the home first: the import refuses while one runs.
  """

  use Mix.Task

  @impl true
  def run(args) do
    args = Mix.Tasks.HalC2.Home.take_flags!(args)

    case OptionParser.parse(args, strict: [project: :string]) do
      {opts, [file], []} ->
        Mix.Task.run("app.config")

        imported =
          HalC2.StoreGuard.writing(HalC2.Store.home_path(), fn ->
            with {:ok, result} <- HalC2.ThreadArchive.import_file(file, project: opts[:project]),
                 do: {:ok, Map.update!(result, :project, &project_title/1)}
          end)

        case imported do
          {:ok, result} ->
            Mix.shell().info("Imported #{result.title} into #{result.project}.")
            Enum.each(result.notes, fn note -> Mix.shell().info(note) end)

          {reason, message} when reason in [:error, :refused] ->
            Mix.raise(message)
        end

      _ ->
        Mix.raise("usage: mix hal_c2.thread.import FILE [--project PROJECT]")
    end
  end

  defp project_title(id) do
    Enum.find_value(HalC2.ThreadArchive.local_projects(), id, fn project ->
      if project["id"] == id, do: project["title"]
    end)
  end
end
