defmodule HalC2.Web.ProtocolEncodeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HalC2.Web.Protocol

  # Clients of every version read these frames, so their text stays what `JSON` makes of them.
  test "a frame is its message as JSON encodes it, and knows its id" do
    for message <- [
          %{"t" => "pong"},
          %{},
          %{"t" => "config", "id" => 12, "mc" => "a@b", "config" => %{"þ" => [1, nil, "x\n\""]}},
          %{"id" => 0, "a" => %{"id" => 5}},
          # Past 32 keys a map keeps them in another order.
          Map.new(1..50, &{"key#{&1}", &1}) |> Map.put("id", 3)
        ] do
      {:text, text} = frame = Protocol.encode(message)
      assert IO.iodata_to_binary(text) == JSON.encode!(message)
      assert Protocol.id(frame) == (message["id"] && Integer.to_string(message["id"]))
    end
  end

  test "text that is not UTF-8 is replaced, and the log says where in the message it was" do
    message = %{"t" => "config", "id" => 1, "config" => %{"label" => <<"a", 0xFF>>}}

    {frame, log} = with_log(fn -> Protocol.encode(message) end)
    {:text, text} = frame
    assert text |> IO.iodata_to_binary() |> JSON.decode!() |> get_in(["config", "label"]) == "a�"
    assert Protocol.id(frame) == "1"
    assert log =~ "socket message: replaced text that is not UTF-8 at $.config.label"
  end
end
