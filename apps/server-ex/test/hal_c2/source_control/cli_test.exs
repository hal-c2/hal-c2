defmodule HalC2.SourceControl.CliTest do
  use ExUnit.Case, async: true

  alias HalC2.SourceControl.{Cli, HostError}

  @token "gho_" <> String.duplicate("a1B2", 9)

  test "what a tool said is told without the lines of its token" do
    assert Cli.first_line("\n  - Token: #{@token}\n  - Token scopes: 'repo'\n  X failed\n") ==
             "X failed"

    assert Cli.first_line("  ✓ Token found: glpat-abcdefghijklmnopqrst\n") == nil

    assert Cli.first_line("- The token in keyring is invalid.") ==
             "- The token in keyring is invalid."
  end

  test "a host's token anywhere else in what a tool said is replaced" do
    for token <- [
          @token,
          "github_pat_11ABCDEFG0abcdefghijkl_xyz",
          "glpat-abcdefghijklmnopqrst",
          "gloas-abcdefghijklmnopqrst"
        ],
        do:
          assert(
            Cli.first_line("bad credential #{token} given") == "bad credential [REDACTED] given"
          )
  end

  test "a GitLab login that can no longer be renewed is a sign-in problem" do
    said =
      ~s(Post "https://gitlab.com/oauth/token": oauth2: "invalid_grant" "The grant is invalid.")

    assert Cli.classify("glab", said) == :unauthenticated
    assert %{kind: :authentication} = HostError.classify(said)
    assert Cli.classify("glab", "dial tcp: lookup gitlab.com: no such host") == :failed
  end
end
