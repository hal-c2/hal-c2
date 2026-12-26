defmodule HalC2.SourceControl.Http do
  @moduledoc """
  The HTTP requests the MC makes to a source control host's API itself (Bitbucket,
  and Forgejo through `fj`'s stored token). Redirects are not followed, so a
  credential never travels to another origin.

  An answer is read here a piece at a time from a connection of its own, which is closed
  whatever came: `:httpc` hands over only a whole answer, however long the host makes it.
  """

  @timeout 30_000
  @max_bytes 8 * 1024 * 1024

  @doc """
  `{:ok, status, headers, body}` (header names lowercased), `{:error, :timeout}` when
  the whole answer did not come within the timeout (a body that stalls part way
  included), `{:error, :too_large}` for a body over 8 MB, which is read no further, or
  `{:error, detail}` when no answer came. Options: `:body` (sent as JSON when not a
  binary), `:timeout` (ms).
  """
  def request(method, url, headers, opts \\ []) do
    deadline = now() + (opts[:timeout] || @timeout)
    uri = URI.parse(url)
    verb = method |> to_string() |> String.upcase()
    {headers, body} = content(headers, opts[:body])

    case connect(uri, deadline - now()) do
      {:ok, conn} ->
        try do
          case Mint.HTTP.request(conn, verb, target(uri), headers, body) do
            {:ok, conn, _ref} -> answer(conn, deadline, %{body: [], size: 0, done: false})
            {:error, _conn, error} -> failed(error)
          end
        after
          Mint.HTTP.close(conn)
        end

      {:error, error} ->
        failed(error)
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp content(headers, nil), do: {[{"connection", "close"} | headers], nil}

  defp content(headers, body) do
    {headers, nil} = content(headers, nil)
    body = if is_binary(body), do: body, else: JSON.encode!(body)
    {[{"content-type", "application/json"} | headers], body}
  end

  defp target(uri), do: (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

  # Passive: nothing of the connection ever reaches the caller's mailbox.
  defp connect(%URI{scheme: scheme, host: host, port: port}, timeout) do
    {scheme, tls} =
      case scheme do
        "https" -> {:https, :httpc.ssl_verify_host_options(true)}
        "http" -> {:http, []}
      end

    Mint.HTTP.connect(scheme, host, port,
      mode: :passive,
      protocols: [:http1],
      transport_opts: [timeout: timeout, send_timeout: timeout] ++ tls
    )
  end

  defp answer(conn, deadline, read) do
    left = deadline - now()

    {conn, parts, error} =
      case left > 0 && Mint.HTTP.recv(conn, 0, left) do
        false -> {conn, [], %{reason: :timeout}}
        {:ok, conn, parts} -> {conn, parts, nil}
        {:error, conn, error, parts} -> {conn, parts, error}
      end

    read = Enum.reduce(parts, read, &take/2)

    cond do
      read.size > @max_bytes -> {:error, :too_large}
      read.done -> {:ok, read.status, read.headers, IO.iodata_to_binary(read.body)}
      error -> failed(error)
      true -> answer(conn, deadline, read)
    end
  end

  # A status starts an answer: the ones before the last (`103 Early Hints`) are not it.
  defp take({:status, _, status}, read), do: Map.merge(read, %{status: status, headers: %{}})
  defp take({:headers, _, more}, read), do: update_in(read.headers, &Map.merge(&1, Map.new(more)))
  defp take({:done, _}, read), do: %{read | done: true}

  defp take({:data, _, data}, read),
    do: %{read | body: [read.body, data], size: read.size + byte_size(data)}

  defp failed(%{reason: :timeout}), do: {:error, :timeout}
  defp failed(error), do: {:error, "The host could not be reached: #{Exception.message(error)}"}

  defp now, do: System.monotonic_time(:millisecond)
end
