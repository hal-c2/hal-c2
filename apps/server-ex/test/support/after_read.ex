defmodule HalC2.Test.AfterRead do
  @moduledoc """
  Changes a file right after a process has read it: someone else saving it between a
  service's read and its write, at that very point and without waiting on time.

  `File.read/1`, `File.write/2` and `File.rename/2` all go through Erlang's one file
  server. The change is made there, after the read is answered and before the server
  takes its next request, so whatever the reader does next with files finds it made.
  """

  @server :file_server_2

  @doc """
  Once `reader` has next read `path`, `text` is written to it, past the file server. Ends
  with the first such read: `made?/1` tells whether it came, and must be called, as it
  also takes the change back where it did not.
  """
  def write(reader, path, text), do: write_each(reader, path, [text])

  @doc """
  As `write/3`, one of `texts` after each of `reader`'s next reads of `path`, nil for a
  read nothing is written after. `made/1` tells how many were.
  """
  def write_each(reader, path, [_ | _] = texts) do
    ref = make_ref()
    test = self()

    # The state is never a pair, which `:sys` would take for a function and its state.
    hook = fn
      [_ | _] = left, {:in, {:"$gen_call", {^reader, _} = from, {:read_file, read}}}, _ ->
        if IO.chardata_to_string(read) == path, do: {:read, from, left}, else: left

      {:read, from, [text | left]}, {:out, _, from, _}, _ ->
        if text do
          :ok = :prim_file.write_file(path, text)
          send(test, {ref, :made})
        end

        if left == [], do: :done, else: left

      state, _, _ ->
        state
    end

    :ok = :sys.install(@server, {ref, hook, texts})
    ref
  end

  @doc "Whether the change `write/3` gave `ref` for was made; from now on it never is."
  def made?(ref), do: made(ref) > 0

  @doc "How many of the changes `write_each/3` gave `ref` for were made; no more are."
  def made(ref) do
    :ok = :sys.remove(@server, ref)
    count(ref, 0)
  end

  defp count(ref, made) do
    receive do
      {^ref, :made} -> count(ref, made + 1)
    after
      0 -> made
    end
  end
end
