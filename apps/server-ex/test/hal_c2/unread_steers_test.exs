defmodule HalC2.Orchestration.UnreadSteersTest do
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.UnreadSteers

  @titles {"Pi never read your message", "Pi never read your messages"}
  @lead "The turn stopped before Pi read"

  test "one steer gets the singular title and ask" do
    assert UnreadSteers.notice(["use staging"], @titles, @lead) == %{
             "title" => "Pi never read your message",
             "message" =>
               ~s(The turn stopped before Pi read "use staging". Send it again if you still need it.)
           }
  end

  test "several steers are quoted in order under the plural title and ask" do
    assert UnreadSteers.notice(["first", "second"], @titles, @lead) == %{
             "title" => "Pi never read your messages",
             "message" =>
               ~s(The turn stopped before Pi read "first", "second". ) <>
                 "Send them again if you still need them."
           }
  end

  test "a steer with only attachments is named as such" do
    %{"message" => message} = UnreadSteers.notice(["  ", nil], @titles, @lead)
    assert message =~ ~s["(attachments only)", "(attachments only)"]
  end

  test "a long steer is cut at 200 characters" do
    long = String.duplicate("a", 199) <> "bc"
    %{"message" => message} = UnreadSteers.notice([long], @titles, @lead)
    assert message =~ ~s["#{String.duplicate("a", 199)}b…"]
    refute message =~ "bc"

    exact = String.duplicate("z", 200)
    assert UnreadSteers.notice([exact], @titles, @lead)["message"] =~ ~s["#{exact}"]
  end
end
