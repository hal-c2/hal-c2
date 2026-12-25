defmodule HalC2.TextJSONTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HalC2.TextJSON

  test "valid terms encode as JSON does" do
    term = %{"providers" => [%{"label" => "Opus ✓", "n" => 1}]}
    assert IO.iodata_to_binary(TextJSON.encode_to_iodata!(term, "test")) == JSON.encode!(term)
  end

  test "text that is not UTF-8 is replaced, and the log names where it was" do
    term = %{"providers" => [%{"label" => "ok"}, %{"label" => <<"Big ", 0xE2, 0x04>>}]}

    log =
      capture_log(fn ->
        assert {%{"providers" => [_, %{"label" => "Big �\u0004"}]}, json} =
                 TextJSON.checked(term, "test answer")

        assert JSON.decode!(json)["providers"] |> Enum.at(1) |> Map.get("label") ==
                 "Big �\u0004"
      end)

    assert log =~ "test answer: replaced text that is not UTF-8 at $.providers[1].label"
  end

  test "a file's JSON may start with one byte-order mark, and only there" do
    assert TextJSON.decode_file("\uFEFF{\"a\": 1}") == {:ok, %{"a" => 1}}
    assert TextJSON.decode_file("{\"a\": 1}") == {:ok, %{"a" => 1}}
    assert {:error, _} = TextJSON.decode_file("\uFEFF\uFEFF{}")
    assert {:error, _} = TextJSON.decode_file(" \uFEFF{}")
    assert {:error, _} = TextJSON.decode_file("{}\uFEFF")
    assert TextJSON.drop_bom("\uFEFF\uFEFFa") == "\uFEFFa"
  end

  test "a string cut inside a character, and a bad key, are repaired too" do
    assert {%{"�" => "ab�"}, ["$.� (key)", "$.�"]} =
             TextJSON.repair(%{<<0xFF>> => <<"ab", 0xE2>>})
  end

  test "a term that is not encoded here is repaired and logged only when it must be" do
    assert TextJSON.valid(%{"a" => ["b"]}, "t") == %{"a" => ["b"]}

    {repaired, log} = with_log(fn -> TextJSON.valid(%{"a" => [<<0xFF>>]}, "t") end)
    assert repaired == %{"a" => ["�"]}
    assert log =~ "t: replaced text that is not UTF-8 at $.a[0]"
  end

  test "other encoding failures still raise" do
    assert_raise Protocol.UndefinedError, fn -> TextJSON.encode_to_iodata!(%{"t" => {1}}, "t") end
  end
end
