defmodule HalC2.RedactTest do
  use ExUnit.Case, async: true

  alias HalC2.Redact

  # Found by prop/hal_c2/redact_prop_test.exs: the first parameter's value swallowed the
  # address inside it, and the ticket in that address was never read.
  test "a credential in an address held in another parameter's value is redacted" do
    assert Redact.text("url=http://127.0.0.1:3780/ws?wsTicket=s3cret&keep=visible") ==
             "url=http://127.0.0.1:3780/ws?wsTicket=[REDACTED]&keep=visible"
  end

  test "a failed request's conn in log metadata keeps no credential" do
    conn = Plug.Test.conn(:get, "/ws?dpop=s3cret&keep=visible") |> Plug.Conn.fetch_query_params()
    event = %{level: :error, msg: {:string, "boom"}, meta: %{conn: conn}}

    %{meta: %{conn: redacted}} = Redact.log_filter(event, nil)

    refute inspect(redacted, limit: :infinity) =~ "s3cret"
    assert redacted.query_params == %{"dpop" => "[REDACTED]", "keep" => "visible"}
  end
end
