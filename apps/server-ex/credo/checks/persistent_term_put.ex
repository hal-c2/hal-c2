defmodule HalC2.Credo.PersistentTermPut do
  use Credo.Check,
    id: "HC002",
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      Store persistent terms with `HalC2.PersistentTerm.put/2`, not
      `:persistent_term.put/2`.

      ERTS stores a part of a literal string (one read from another persistent term
      or from a module's code) without holding on to the bytes under it, which are
      freed when that term is replaced or the module is purged, and the stored string
      then reads as whatever reuses the memory. `HalC2.PersistentTerm.put/2` copies the
      value's binaries first.
      """
    ]

  @impl true
  def run(%SourceFile{} = source_file, params) do
    issue_meta = IssueMeta.for(source_file, params)

    if String.ends_with?(source_file.filename, "lib/hal_c2/persistent_term.ex") do
      []
    else
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end
  end

  defp traverse({{:., meta, [:persistent_term, :put]}, _, _} = ast, issues, issue_meta) do
    issue =
      format_issue(issue_meta,
        message: "use `HalC2.PersistentTerm.put/2`, which copies the value's binaries first",
        line_no: meta[:line]
      )

    {ast, [issue | issues]}
  end

  defp traverse(ast, issues, _issue_meta), do: {ast, issues}
end
