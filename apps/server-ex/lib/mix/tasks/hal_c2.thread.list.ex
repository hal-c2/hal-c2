defmodule Mix.Tasks.HalC2.Thread.List do
  @shortdoc "Lists the threads this machine can export"
  @moduledoc """
  Lists the threads this machine holds, most recently updated first, one a line: its
  id, its project's folder and its title, for `mix hal_c2.thread.export`.

      mix hal_c2.thread.list [FOLDER] [--json]

  With `FOLDER`, only the threads of the project in that folder. `--json` prints the list
  as one JSON document, with nothing else on standard output. It only reads the store, so
  the MC may be running or stopped.
  """

  use Mix.Task

  @impl true
  def run(args) do
    args = Mix.Tasks.HalC2.Home.take_flags!(args)

    case OptionParser.parse(args, strict: [json: :boolean]) do
      {opts, [], []} -> list(nil, opts[:json])
      {opts, [folder], []} -> list(folder, opts[:json])
      _ -> Mix.raise("usage: mix hal_c2.thread.list [FOLDER] [--json]")
    end
  end

  defp list(folder, true),
    do: HalC2.Pair.logging_errors_only(fn -> folder |> threads() |> print(true) end)

  defp list(folder, _), do: folder |> threads() |> print(false)

  defp threads(folder) do
    path = HalC2.Store.home_path()
    threads = if File.exists?(path), do: HalC2.ThreadArchive.exportable(path), else: []

    if folder do
      # A quoted `"~/My Project"` is in the home folder (upstream #30721).
      folder = folder |> HalC2.Paths.expand_home(HalC2.Paths.user_home()) |> real()
      Enum.filter(threads, &(&1["project"] && real(&1["project"]) == folder))
    else
      threads
    end
  end

  defp real(folder), do: HalC2.Paths.canonical(Path.expand(folder)) || Path.expand(folder)

  defp print(threads, json?) do
    cond do
      json? -> Mix.shell().info(JSON.encode!(threads))
      threads == [] -> Mix.shell().info("No threads found.")
      true -> for t <- threads, do: Mix.shell().info(line(t))
    end
  end

  defp line(thread),
    do: Enum.map_join([thread["id"], thread["project"], thread["title"]], "\t", &one_line/1)

  # Breaks, tabs and other control characters as spaces: one thread, one line.
  defp one_line(nil), do: ""
  defp one_line(text), do: String.replace(text, ~r/[\x00-\x1f\x7f]/, " ")
end
