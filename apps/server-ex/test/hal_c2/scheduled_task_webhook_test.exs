defmodule HalC2.ScheduledTasks.WebhookTest do
  use ExUnit.Case, async: true

  alias HalC2.ScheduledTasks.Webhook

  defp request(body, headers \\ [], query \\ ""),
    do: Webhook.request(headers, query, JSON.encode!(body))

  defp hex(secret, raw),
    do: Base.encode16(:crypto.mac(:hmac, :sha256, secret, raw), case: :lower)

  describe "signed?/3" do
    @github %{"header" => "X-Hub-Signature-256", "encoding" => "hex", "prefix" => "sha256="}

    test "takes a hex signature of the raw body in either case, after its prefix" do
      raw = ~s({"a":1})
      given = "sha256=" <> hex("s", raw)

      assert Webhook.signed?(
               @github,
               "s",
               Webhook.request([{"x-hub-signature-256", given}], "", raw)
             )

      upper = Webhook.request([{"X-Hub-Signature-256", String.upcase(given)}], "", raw)
      assert Webhook.signed?(@github, "s", upper)
    end

    test "turns away a wrong secret, a changed body, no header and no stored secret" do
      raw = ~s({"a":1})
      signed = Webhook.request([{"x-hub-signature-256", "sha256=" <> hex("s", raw)}], "", raw)
      refute Webhook.signed?(@github, "other", signed)
      refute Webhook.signed?(@github, nil, signed)

      changed = Webhook.request([{"x-hub-signature-256", "sha256=" <> hex("s", raw)}], "", "{}")
      refute Webhook.signed?(@github, "s", changed)
      refute Webhook.signed?(@github, "s", Webhook.request([], "", raw))
    end

    test "takes base64, and any request when the task asks for no signature" do
      signature = %{"header" => "X-Sig", "encoding" => "base64"}
      mac = Base.encode64(:crypto.mac(:hmac, :sha256, "s", "x"))
      assert Webhook.signed?(signature, "s", Webhook.request([{"x-sig", mac}], "", "x"))
      assert Webhook.signed?(nil, nil, Webhook.request([], "", "x"))
    end
  end

  describe "filter/2" do
    test "passes when every filter matches and names the first that fails" do
      req = request(%{"action" => "opened", "n" => 3}, [{"X-Event", "push"}], "ref=main")

      assert :ok =
               Webhook.filter(
                 [
                   %{"path" => "body.action", "op" => "equals", "value" => "opened"},
                   %{"path" => "body.n", "op" => "equals", "value" => "3"},
                   %{"path" => "headers.x-event", "op" => "startsWith", "value" => "pu"},
                   %{"path" => "query.ref", "op" => "in", "value" => ["main", "dev"]}
                 ],
                 req
               )

      assert {:filtered, "Filter 2 (body.action) did not match."} =
               Webhook.filter(
                 [
                   %{"path" => "body.n", "op" => "exists"},
                   %{"path" => "body.action", "op" => "notEquals", "value" => "opened"}
                 ],
                 req
               )
    end

    test "fans out over a list and fails on a value the request does not have" do
      req = request(%{"labels" => [%{"name" => "bug"}, %{"name" => "ui"}]})

      assert :ok =
               Webhook.filter(
                 [%{"path" => "body.labels[].name", "op" => "equals", "value" => "ui"}],
                 req
               )

      assert {:filtered, _} =
               Webhook.filter(
                 [%{"path" => "body.labels[].name", "op" => "notEquals", "value" => "ui"}],
                 req
               )

      for op <- ~w(equals notEquals exists) do
        assert {:filtered, _} =
                 Webhook.filter([%{"path" => "body.missing", "op" => op, "value" => "x"}], req)
      end
    end
  end

  describe "render/2" do
    test "sends a prompt with no placeholders as written" do
      assert Webhook.render("Check the build", request(%{"a" => 1})) == "Check the build"
    end

    test "frames each value as request data and never fills placeholders inside one" do
      prompt = Webhook.render("Triage {{body.text}}", request(%{"text" => "{{headers.secret}}"}))
      [_, tag] = Regex.run(~r/<(request-data-[0-9a-f]+)>/, prompt)

      assert prompt =~ "Triage <#{tag}>{{headers.secret}}</#{tag}>"
      assert prompt =~ "Text inside <#{tag}> tags was copied from the webhook request."
    end
  end

  describe "key/2" do
    test "is nil when the request fills none of the key" do
      assert Webhook.key("{{headers.x-id}}", request(%{})) == nil
      assert Webhook.key(nil, request(%{})) == nil
      assert Webhook.key("id-{{headers.x-id}}", request(%{}, [{"X-Id", "7"}])) == "id-7"
    end
  end

  describe "refused/1" do
    test "takes a full schedule and says what is wrong with a bad one" do
      assert Webhook.refused(%{
               "signature" => %{"header" => "X-Hub-Signature-256", "encoding" => "hex"},
               "filters" => [%{"path" => "body.action", "op" => "exists"}],
               "dedupe" => %{"replayKey" => "{{headers.x-github-delivery}}"}
             }) == nil

      assert Webhook.refused(%{"signature" => %{"header" => "X Sig", "encoding" => "hex"}}) =~
               "header and its encoding"

      assert Webhook.refused(%{"filters" => [%{"path" => "env.HOME", "op" => "exists"}]}) =~
               "Filter 1:"

      assert Webhook.refused(%{"dedupe" => %{"replayKey" => "fixed"}}) =~ "needs a placeholder"

      assert Webhook.refused(%{"dedupe" => %{"coalesceWindowSeconds" => 60}}) =~
               "not supported yet"
    end
  end
end
