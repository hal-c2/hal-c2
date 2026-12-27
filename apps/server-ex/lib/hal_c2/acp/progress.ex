defmodule HalC2.Acp.Progress do
  @moduledoc """
  Which reports of a running tool's output the thread shows. An agent sends the output so
  far whole, often many times a second, and each one shown is a write to the thread's log
  that every client gets. So the first is shown, and every change of the tool's title or
  status, and between those one that brings 256 new characters, or the tenth since one was
  shown.

  A report held back is kept (`held/1`): the runtime writes it when the tool or its turn
  ends without a later one, so the thread always ends with the last output reported.
  """

  alias HalC2.Acp.Antigravity.Protocol
  alias HalC2.Orchestration.CommandTail

  @new_characters 256
  @skipped 10

  # `about` is the title and status last reported, `output` the output last reported, cut
  # to what the thread keeps, `size` its bytes before the cut and `shown` those of the
  # output last shown.
  @type t :: %{
          about: %{optional(:title) => term, optional(:status) => term},
          output: String.t() | nil,
          size: non_neg_integer,
          shown: non_neg_integer,
          skipped: non_neg_integer,
          held: boolean
        }

  @doc """
  Takes in one report of a tool of the kind `kind`: its `about`, with only what the report
  names, and its output so far, nil when the report has none. `cut` is how many bytes the
  output had before those, for one that comes without its start. Says whether to show the
  output, which is then the progress's `output`.
  """
  @spec report(t | nil, :command | :tool, map, String.t() | nil, non_neg_integer) :: {boolean, t}
  def report(progress, kind, about, output, cut \\ 0)

  def report(nil, kind, about, output, cut) do
    progress = %{about: about, output: nil, size: 0, shown: 0, skipped: 0, held: false}
    report(progress, kind, about, output, cut)
  end

  # A terminal opens with nothing in it, which is not its first output.
  def report(%{output: nil} = progress, kind, about, "", cut),
    do: report(progress, kind, about, nil, cut)

  def report(progress, kind, about, output, cut) do
    about = Map.merge(progress.about, about)
    retold? = about != progress.about
    next = taken(%{progress | about: about}, kind, output, cut)
    changed? = {next.size, next.output} != {progress.size, progress.output}

    cond do
      changed? and (retold? or progress.output == nil or due?(next, output)) -> show(next)
      changed? -> {false, %{next | held: true, skipped: progress.skipped + 1}}
      retold? and progress.held -> show(next)
      true -> {false, next}
    end
  end

  @doc "The output last reported when the thread does not show it, or nil."
  @spec held(t | nil) :: String.t() | nil
  def held(%{held: true, output: output}), do: output
  def held(_progress), do: nil

  @doc """
  The newest part of a tool's output, which is what the thread keeps of it: a command's
  as `CommandTail.kept/0` says, any other tool's last 8,000 characters under a line that
  says the rest was cut.
  """
  @spec tail(:command | :tool, String.t()) :: String.t()
  def tail(:command, output), do: CommandTail.cut(output, CommandTail.kept())
  def tail(:tool, output), do: Protocol.bound(output)

  defp show(progress),
    do: {true, %{progress | held: false, skipped: 0, shown: progress.size}}

  defp taken(progress, _kind, nil, _cut), do: progress

  defp taken(progress, kind, output, cut),
    do: %{progress | output: tail(kind, output), size: cut + byte_size(output)}

  defp due?(%{skipped: skipped}, _output) when skipped + 1 >= @skipped, do: true

  # Characters are at least a byte each, so most reports are never counted.
  defp due?(%{shown: shown, size: size}, output) do
    case size - shown do
      grown when grown >= @new_characters ->
        new = min(grown, byte_size(output))
        String.length(binary_part(output, byte_size(output), -new)) >= @new_characters

      grown ->
        -grown >= @new_characters
    end
  end
end
