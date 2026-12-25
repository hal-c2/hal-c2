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
  def write(reader, path, text) do
    ref = make_ref()
    test = self()

    # The state is never a pair, which `:sys` would take for a function and its state.
    hook = fn
      :waiting, {:in, {:"$gen_call", {^reader, _} = from, {:read_file, read}}}, _ ->
        if IO.chardata_to_string(read) == path, do: {:read, from, path}, else: :waiting

      {:read, from, path}, {:out, _, from, _}, _ ->
        :ok = :prim_file.write_file(path, text)
        send(test, {ref, :made})
        :done

      state, _, _ ->
        state
    end

    :ok = :sys.install(@server, {ref, hook, :waiting})
    ref
  end

  @doc "Whether the change `write/3` gave `ref` for was made; from now on it never is."
  def made?(ref) do
    :ok = :sys.remove(@server, ref)

    receive do
      {^ref, :made} -> true
    after
      0 -> false
    end
  end
end
