defmodule HalC2.ScheduledTasks.WebhookEndpoint do
  @moduledoc """
  The URL a webhook task runs on: `POST /hooks/scheduled-tasks/<task id>/<token>`.
  `HalC2.Web.Router` hands it the request before any body parser reads it, so a
  signature is checked over the bytes the sender signed.

  The token in the URL is the request's authorization. A wrong token and a task that
  does not exist answer the same 404, and any method but POST answers 405 without
  looking the task up, so a link checker's HEAD never runs one. A body is read up to
  1 MiB; a bigger one answers 413. What happens next is
  `HalC2.ScheduledTasks.deliver/3`'s.
  """

  import Plug.Conn

  @max_body 1_048_576
  @chunk 65_536

  def call(%{method: "POST"} = conn, id, token) do
    # The token is looked at before the body is read, so a wrong URL costs no read,
    # and again when the request is let in (`deliver/3`), past a rotation meanwhile.
    with {:ok, _hook} <- HalC2.ScheduledTasks.webhook(id, token),
         {:ok, raw, conn} <- body(conn) do
      request = HalC2.ScheduledTasks.Webhook.request(conn.req_headers, conn.query_string, raw)
      answer(conn, HalC2.ScheduledTasks.deliver(id, token, request))
    else
      :not_found -> text(conn, 404, "Not found.")
      {:refused, status, message} -> text(conn, status, message)
      :too_large -> text(conn, 413, "The body is over 1 MiB.")
      :unreadable -> text(conn, 400, "The body could not be read.")
    end
  end

  def call(conn, _id, _token),
    do: conn |> put_resp_header("allow", "POST") |> text(405, "This webhook takes POST.")

  defp body(conn) do
    with [length | _] <- get_req_header(conn, "content-length"),
         {n, ""} when n > @max_body <- Integer.parse(length) do
      :too_large
    else
      _ -> read_all(conn, [], 0)
    end
  end

  # The body in chunks, its bytes counted: an adapter's `:length` is how much it
  # reads before answering, not a cap on what it hands back, and a chunked body
  # says no length up front.
  defp read_all(conn, chunks, size) do
    case read_body(conn, length: @chunk, read_length: @chunk) do
      {status, chunk, conn} when status in [:ok, :more] ->
        size = size + byte_size(chunk)

        cond do
          size > @max_body -> :too_large
          status == :more -> read_all(conn, [chunks | chunk], size)
          true -> {:ok, IO.iodata_to_binary([chunks | chunk]), conn}
        end

      {:error, _} ->
        :unreadable
    end
  end

  defp answer(conn, :not_found), do: text(conn, 404, "Not found.")

  defp answer(conn, {:accepted, delivery}),
    do: json(conn, 202, %{"deliveryId" => delivery, "outcome" => "accepted"})

  defp answer(conn, {:ignored, outcome, delivery}),
    do: json(conn, 202, %{"deliveryId" => delivery, "outcome" => outcome})

  defp answer(conn, {:refused, 404, _message}), do: text(conn, 404, "Not found.")

  defp answer(conn, {:refused, status, message}) when status in [429, 503],
    do: conn |> put_resp_header("retry-after", "60") |> text(status, message)

  defp answer(conn, {:refused, status, message}), do: text(conn, status, message)

  defp text(conn, status, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, message)
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, JSON.encode!(body))
  end
end
