defmodule HalC2.StoreFailure do
  @moduledoc """
  What the user is told when a command fails on the MC's own storage: what to do on the
  machine running the MC, and apart from it, in `"explanation"`, which database it was and
  what SQLite said. A client that doesn't know `"explanation"` shows the message alone.
  """

  # SQLite's own words (`sqlite3ErrStr`), which is all exqlite hands on.
  @said %{
    "unable to open database file" => :cannot_open,
    "database or disk is full" => :full,
    "attempt to write a readonly database" => :read_only
  }

  @guidance %{
    cannot_open:
      "The MC could not open its database. On the machine running the MC, " <>
        "check free space and that its data folder is writable.",
    full:
      "The MC has run out of disk space. On the machine running the MC, " <>
        "free disk space and try again.",
    read_only:
      "The MC may not write its database. On the machine running the MC, " <>
        "make the data folder writable and try again."
  }

  @doc """
  The answer to a command that failed with `reason` (an exception, an exit's reason or
  what the store answered), or nil when it is not one the user can clear up on the disk.
  """
  @spec told(term) :: %{String.t() => String.t()} | nil
  def told(reason) do
    with said when said != nil <- said(reason) do
      message = @guidance[@said[said]]

      %{
        "message" => message,
        "explanation" =>
          "#{message}\n\nThe database is #{HalC2.Store.home_path()}. SQLite said: #{said}."
      }
    end
  end

  # Only the shapes a failed store call takes are opened: an exit also names the call that
  # was made, whose arguments can hold a message with these very words.
  defp said(said) when is_map_key(@said, said), do: said
  # exqlite's word for SQLITE_CANTOPEN as a connection opens.
  defp said(:database_open_failed), do: "unable to open database file"
  defp said(%MatchError{term: term}), do: said(term)
  defp said(%HalC2.Streams.Unrecorded{error: error}), do: said(error)
  defp said({:error, reason}), do: said(reason)
  defp said({reason, {GenServer, :call, _}}), do: said(reason)
  defp said({{:badmatch, term}, stack}) when is_list(stack), do: said(term)
  defp said({reason, stack}) when is_list(stack), do: said(reason)
  defp said(_reason), do: nil
end
