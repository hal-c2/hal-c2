defmodule HalC2.Orchestration.UserFacingErrorsTest do
  use ExUnit.Case, async: true

  import HalC2.Orchestration.UserFacingErrors,
    only: [safe_name: 1, sanitize_failure: 1, scrub_names: 2]

  test "a key under a provider's prefix is redacted, its name kept" do
    assert sanitize_failure("OPENAI_API_KEY=sk-abc is invalid") ==
             "OPENAI_API_KEY=[REDACTED] is invalid"

    assert sanitize_failure("set ANTHROPIC_API_KEY: sk-ant-123 first") ==
             "set ANTHROPIC_API_KEY: [REDACTED] first"

    assert sanitize_failure("GITHUB_TOKEN=ghp_x x-auth: abc") ==
             "GITHUB_TOKEN=[REDACTED] x-auth: [REDACTED]"
  end

  test "client secrets, refresh tokens and auth values are redacted, also in JSON" do
    assert sanitize_failure("client_secret=abc&grant=x") == "client_secret=[REDACTED]&grant=x"

    assert sanitize_failure(~s({"refresh_token":"abc","expires":3})) ==
             ~s({"refresh_token":"[REDACTED]","expires":3})

    assert sanitize_failure("auth=xyz") == "auth=[REDACTED]"
  end

  test "values under compound credential keys are hidden, token counts are not credentials" do
    assert sanitize_failure("client_secret=abc refresh_token=def") ==
             "client_secret=[REDACTED] refresh_token=[REDACTED]"

    assert sanitize_failure(~s({"client_secret":"abc"})) ==
             ~s({"client_secret":"[REDACTED]"})

    assert sanitize_failure("clientSecret: abc") == "clientSecret: [REDACTED]"

    assert sanitize_failure("refreshToken=abc accessToken: def") ==
             "refreshToken=[REDACTED] accessToken: [REDACTED]"

    assert sanitize_failure("max_tokens=4096 input_tokens: 12") ==
             "max_tokens=4096 input_tokens: 12"
  end

  test "an authorization header loses its value and keeps its scheme" do
    assert sanitize_failure("Authorization: Bearer abc") == "Authorization: Bearer [REDACTED]"
    assert sanitize_failure(~s("authorization": "sk-1")) == ~s("authorization": "[REDACTED]")
  end

  test "a bearer or basic credential outside a header is redacted when token-shaped" do
    assert sanitize_failure("sent Basic dXNlcjpwYXNz and bearer abc123def") ==
             "sent Basic [REDACTED] and bearer [REDACTED]"

    assert sanitize_failure("invalid bearer sk-proj-AbC123xyz789qwerty") ==
             "invalid bearer [REDACTED]"

    assert sanitize_failure("Bearer sk-ant-api03-abcdefgh, Bearer abc.def.ghi123") ==
             "Bearer [REDACTED], Bearer [REDACTED]"
  end

  test "prose that says basic or bearer reads as written" do
    for text <- [
          "basic auth failed",
          "Basic plan quota exceeded",
          "Basic Authentication is not enabled",
          "The server requires Basic authentication.",
          "expected Bearer authorization/token",
          "a bearer token is required"
        ],
        do: assert(sanitize_failure(text) == text)
  end

  test "a file URL keeps its path; other URLs lose credentials and query" do
    assert sanitize_failure("cannot read file:///home/me/project/mise.toml") ==
             "cannot read file:///home/me/project/mise.toml"

    assert sanitize_failure("GET https://bob:pw@example.com/v1?key=1#x failed") ==
             "GET https://example.com/v1 failed"

    assert sanitize_failure("could not reach http://[::1 broken") ==
             "could not reach [REDACTED_URL] broken"
  end

  test "a structured failure is cleaned in its message, a long one is cut" do
    assert %{"class" => "provider_error", "message" => "password=[REDACTED]"} =
             sanitize_failure(%{"class" => "provider_error", "message" => "password=hunter2"})

    cut = sanitize_failure(String.duplicate("a", 5_000))
    assert String.length(cut) == 4_096 and String.ends_with?(cut, "…")
    assert sanitize_failure(nil) == nil
  end

  test "a name the user gave is shown without credentials, query, fragment or control characters" do
    assert safe_name("https://sam:s3cret@example.com/acme/shop.git?token=abc#top") ==
             "https://example.com/acme/shop.git"

    assert safe_name("acme/\nsh\top") == "acme/ sh op"
    refute safe_name("https://sam:s\x01cret@example.com/acme/shop.git") =~ "cret"
    assert safe_name("acme/shop") == "acme/shop"
    assert String.length(safe_name(String.duplicate("x", 1_000))) == 256
  end

  test "a host's words keep naming what the user gave, only as it may be shown" do
    named = "https://sam:s3cret@example.com/acme/shop/pull/7?token=abc"

    assert scrub_names("no pull request found for '#{named}'", [named]) ==
             "no pull request found for 'https://example.com/acme/shop/pull/7'"

    assert scrub_names("'#{String.duplicate("x", 300)}' not found", [String.duplicate("x", 300)]) ==
             "'#{String.duplicate("x", 256)}' not found"

    assert scrub_names("refused", [nil, ""]) == "refused"
  end
end
