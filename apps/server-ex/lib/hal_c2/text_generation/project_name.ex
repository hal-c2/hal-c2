defmodule HalC2.TextGeneration.ProjectName do
  @moduledoc """
  A project's name in a thread title: the sidebar already shows it beside the title, so a
  generated one leaves it out (upstream #33418). The writer is asked to
  (`Prompts.thread_title/7`), and `leave_out/2` checks its answer.
  """

  # A word after the name that needs it: "Compare FireForge with ...", "FireForge and ...".
  @needs_it "(?:to|as|and|or|vs\\.?|versus|with|from|into|onto|than|against|is|are|was|has)"
  # A word before the name that makes it the subject: "Why FireForge fails on boot".
  @asks "(?<!\\bwhy )(?<!\\bhow )(?<!\\bwhen )(?<!\\bwhere )(?<!\\bwhat )(?<!\\bif )(?<!\\bthat )"
  # What ties the name to the words before it, and goes with it at the end of a title.
  @tie "(?:\\s+(?:in|for|on|of|to|at|from|within|inside|across)(?:\\s+the)?\\s+|\\s*[-–—:|·]\\s*|\\s+)"

  @doc """
  `title` without the project's `name`, or `title` as it is when what is left would not
  read as a title: the name is all or nearly all of it, other words lean on it, the thread
  is about naming, or the name is an ordinary word (`web`, `Release notes`) the title may
  use for itself.
  """
  @spec leave_out(String.t(), String.t() | nil) :: String.t()
  def leave_out(title, name) do
    name = String.trim(name || "")

    with true <- distinctive?(name),
         false <- title =~ ~r/\b(?:re)?nam(?:e|es|ed|ing)\b|\brebrand/iu,
         left = remove(title, Regex.escape(name)),
         true <- left != title and length(String.split(left)) >= 2 do
      capitalize_as(left, title)
    else
      _ -> title
    end
  end

  # One word nobody writes by chance: "FireForge", "hal-c2", "my_app", "example.com".
  defp distinctive?(name),
    do: name =~ ~r/^\S+$/u and name =~ ~r/\p{Ll}\p{Lu}|[\p{L}\p{N}][-_.][\p{L}\p{N}]/u

  # The name on its own: not part of a path, an address or a longer name.
  defp remove(title, name) do
    word = "(?<![\\p{L}\\p{N}_./@-])#{name}(?![\\p{L}\\p{N}_/@-]|\\.\\w)"

    title
    |> String.replace(~r/^\s*[\[(]?#{word}[\])]?(?:['’]s\s+|\s*[-–—:|·]\s*)/iu, "")
    |> String.replace(~r/\s*[\[(]#{word}[\])]/iu, "")
    |> String.replace(~r/#{@tie}#{word}\s*$/iu, "")
    |> String.replace(~r/#{@asks}#{word}(?:['’]s)?\s+(?!#{@needs_it}\b)(?=[\p{L}\p{N}])/iu, "")
    |> String.trim()
  end

  defp capitalize_as(left, title) do
    if title =~ ~r/^\p{Lu}/u do
      {first, rest} = String.split_at(left, 1)
      String.upcase(first) <> rest
    else
      left
    end
  end
end
