defmodule HalC2.PreviewTest do
  use ExUnit.Case, async: false

  setup do
    start_supervised!(HalC2.Preview)
    :ok = HalC2.Preview.subscribe(self())
    :ok
  end

  test "a tab opens, navigates, fails, and closes, with an event for each" do
    {:ok, %{"tabId" => tab, "navStatus" => %{"_tag" => "Loading"}}} =
      HalC2.Preview.open(%{"threadId" => "t1", "url" => "http://localhost:5173/"})

    assert_receive {:hal_c2_preview, _, %{"type" => "opened", "revision" => 1}}

    {:ok, snapshot} =
      HalC2.Preview.navigate(%{
        "threadId" => "t1",
        "tabId" => tab,
        "url" => "http://localhost:5173/a"
      })

    assert %{"navStatus" => %{"_tag" => "Success", "url" => "http://localhost:5173/a"}} = snapshot
    assert_receive {:hal_c2_preview, _, %{"type" => "navigated", "revision" => 2}}

    failed = %{
      "_tag" => "LoadFailed",
      "url" => "http://localhost:5173/b",
      "title" => "",
      "code" => -102,
      "description" => "refused"
    }

    {:ok, nil} =
      HalC2.Preview.report_status(%{
        "threadId" => "t1",
        "tabId" => tab,
        "navStatus" => failed,
        "canGoBack" => true,
        "canGoForward" => false
      })

    assert_receive {:hal_c2_preview, _, %{"type" => "failed", "code" => -102}}

    assert {:ok, %{"sessions" => [%{"canGoBack" => true}], "revision" => 3}} =
             HalC2.Preview.list(%{"threadId" => "t1"})

    {:ok, nil} = HalC2.Preview.close(%{"threadId" => "t1"})
    assert_receive {:hal_c2_preview, _, %{"type" => "closed", "tabId" => ^tab}}
    assert {:ok, %{"sessions" => []}} = HalC2.Preview.list(%{"threadId" => "t1"})
  end

  test "going back after a failure takes a success for the page it left" do
    {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => "t1", "url" => "http://a/"})
    report = &HalC2.Preview.report_status(Map.merge(%{"threadId" => "t1", "tabId" => tab}, &1))
    status = fn tag, url -> %{"navStatus" => %{"_tag" => tag, "url" => url, "title" => ""}} end

    {:ok, nil} = report.(status.("Success", "http://a/"))
    {:ok, nil} = report.(status.("LoadFailed", "http://b/"))
    # Late: the page the failure left.
    {:ok, nil} = report.(status.("Success", "http://a/"))

    assert {:ok, %{"sessions" => [%{"navStatus" => %{"_tag" => "LoadFailed"}}]}} =
             HalC2.Preview.list(%{"threadId" => "t1"})

    # Going back starts a navigation; its success is real.
    {:ok, nil} = report.(status.("Loading", "http://a/"))
    {:ok, nil} = report.(status.("Success", "http://a/"))

    assert {:ok,
            %{"sessions" => [%{"navStatus" => %{"_tag" => "Success", "url" => "http://a/"}}]}} =
             HalC2.Preview.list(%{"threadId" => "t1"})
  end

  test "retrying the failed page keeps the late-report guard" do
    {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => "t1", "url" => "http://a/"})
    report = &HalC2.Preview.report_status(Map.merge(%{"threadId" => "t1", "tabId" => tab}, &1))
    status = fn tag, url -> %{"navStatus" => %{"_tag" => tag, "url" => url, "title" => ""}} end

    {:ok, nil} = report.(status.("Success", "http://a/"))
    {:ok, nil} = report.(status.("LoadFailed", "http://b/"))
    # A retry of B is not a navigation away: A's late success is still late.
    {:ok, nil} = report.(status.("Loading", "http://b/"))
    {:ok, nil} = report.(status.("Success", "http://a/"))

    assert {:ok,
            %{"sessions" => [%{"navStatus" => %{"_tag" => "Loading", "url" => "http://b/"}}]}} =
             HalC2.Preview.list(%{"threadId" => "t1"})
  end

  test "a page that redirects back is not dropped as a late report" do
    {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => "t1", "url" => "http://a/"})
    report = &HalC2.Preview.report_status(Map.merge(%{"threadId" => "t1", "tabId" => tab}, &1))
    status = fn tag, url -> %{"navStatus" => %{"_tag" => tag, "url" => url, "title" => ""}} end

    {:ok, nil} = report.(status.("Success", "http://a/"))
    {:ok, nil} = report.(status.("Loading", "http://b/"))
    # B redirected back to A (/logout to /): no failure, so A's success is real.
    {:ok, nil} = report.(status.("Success", "http://a/"))

    assert {:ok,
            %{"sessions" => [%{"navStatus" => %{"_tag" => "Success", "url" => "http://a/"}}]}} =
             HalC2.Preview.list(%{"threadId" => "t1"})
  end

  test "an unknown tab is a lookup error" do
    assert {:error, %{"_tag" => "PreviewSessionLookupError"}} =
             HalC2.Preview.refresh(%{"threadId" => "t1", "tabId" => "nope"})
  end

  test "an address or viewport outside the limits is refused without opening a tab" do
    secret = "https://user:password@example.com:bad/path?access_token=secret#fragment"

    assert {:error, %{"_tag" => "PreviewInvalidUrlError", "reason" => "parse"} = error} =
             HalC2.Preview.open(%{"threadId" => "t1", "url" => secret})

    refute inspect(error) =~ "password"
    assert error["inputLength"] == String.length(secret)

    for {url, reason} <- [
          {"   ", "empty"},
          {"ftp://example.com/file", "unsupported-protocol"},
          {"http://localhost/" <> String.duplicate("a", 2_048), "too-long"}
        ] do
      assert {:error, %{"reason" => ^reason}} =
               HalC2.Preview.open(%{"threadId" => "t1", "url" => url})
    end

    for {w, h} <- [{239, 800}, {800, 239}, {3_841, 800}, {3_840, 2_161}] do
      viewport = %{"_tag" => "freeform", "width" => w, "height" => h}

      assert {:error, %{"_tag" => "PreviewInvalidInputError", "field" => "viewport"}} =
               HalC2.Preview.open(%{"threadId" => "t1", "viewport" => viewport})
    end

    assert {:ok, %{"sessions" => []}} = HalC2.Preview.list(%{"threadId" => "t1"})

    edge = %{"_tag" => "freeform", "width" => 3_840, "height" => 2_160}

    assert {:ok, %{"viewport" => ^edge}} =
             HalC2.Preview.open(%{"threadId" => "t1", "viewport" => edge})
  end

  test "lengths count UTF-16 code units, not graphemes" do
    {:ok, %{"tabId" => tab}} =
      HalC2.Preview.open(%{"threadId" => "t1", "url" => "http://localhost/"})

    # 300 emoji: 300 graphemes, 600 UTF-16 units.
    title = String.duplicate("😀", 300)

    assert {:error, %{"_tag" => "PreviewInvalidInputError", "field" => "title"}} =
             HalC2.Preview.navigate(%{
               "threadId" => "t1",
               "tabId" => tab,
               "url" => "http://localhost/a",
               "resolvedTitle" => title
             })

    url = "http://localhost/" <> String.duplicate("😀", 1_100)

    assert {:error, %{"reason" => "too-long", "inputLength" => 2_217}} =
             HalC2.Preview.navigate(%{"threadId" => "t1", "tabId" => tab, "url" => url})
  end

  test "a page that renames itself reaches the watchers, its title cut to what they can read" do
    url = "http://localhost/"
    {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => "t1", "url" => url})

    renamed = fn title ->
      {:ok, nil} =
        HalC2.Preview.report_status(%{
          "threadId" => "t1",
          "tabId" => tab,
          "navStatus" => %{"_tag" => "Success", "url" => url, "title" => title},
          "canGoBack" => false,
          "canGoForward" => false
        })

      assert_receive {:hal_c2_preview, _, %{"type" => "navigated", "snapshot" => told}}
      {:ok, %{"sessions" => [listed]}} = HalC2.Preview.list(%{"threadId" => "t1"})
      assert told == listed
      assert %{"_tag" => "Success", "url" => ^url, "title" => shown} = listed["navStatus"]
      shown
    end

    assert renamed.("(1) Inbox") == "(1) Inbox"
    assert renamed.(String.duplicate("t", 512)) == String.duplicate("t", 512)
    assert renamed.(String.duplicate("t", 100_000)) == String.duplicate("t", 512)
    # An emoji is two UTF-16 units: it stays whole or goes.
    assert renamed.(String.duplicate("😀", 300)) == String.duplicate("😀", 256)
    assert renamed.("t" <> String.duplicate("😀", 300)) == "t" <> String.duplicate("😀", 255)
    assert renamed.("") == ""

    # What a page that failed to load called itself is cut too.
    {:ok, nil} =
      HalC2.Preview.report_status(%{
        "threadId" => "t1",
        "tabId" => tab,
        "navStatus" => %{
          "_tag" => "LoadFailed",
          "url" => url,
          "title" => String.duplicate("t", 600),
          "code" => -102,
          "description" => "refused"
        }
      })

    assert_receive {:hal_c2_preview, _, %{"type" => "failed", "title" => title}}
    assert title == String.duplicate("t", 512)
  end
end
