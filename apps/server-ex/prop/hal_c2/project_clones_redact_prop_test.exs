defmodule HalC2.ProjectClonesRedactPropTest do
  @moduledoc """
  `HalC2.ProjectClones.redact/1`: whatever credentials a pasted clone address carries,
  in its user info or its query (hal-c2#3112), the reported address has none, and its
  host and path are untouched.
  """
  use ExUnit.Case, async: true
  use PropCheck

  defp word,
    do:
      let(
        chars <- non_empty(list(oneof(Enum.to_list(?a..?z) ++ ~c"0123456789"))),
        do: to_string(chars)
      )

  # Where a token can ride along: the user info, the query, the fragment.
  defp secrets,
    do:
      let(
        {user, pass, query, fragment} <-
          {oneof([nil, word()]), oneof([nil, word()]), oneof([nil, word()]), oneof([nil, word()])},
        do: %{
          userinfo: user && "#{user}#{pass && ":" <> pass}@",
          query: query && "?private_token=#{query}",
          fragment: fragment && "##{fragment}"
        }
      )

  property "credentials never survive redaction" do
    forall {scheme, secrets, host, path} <-
             {oneof(["https", "http", "ssh", "git"]), secrets(), word(), word()} do
      url =
        "#{scheme}://#{secrets.userinfo}#{host}.com/#{path}.git#{secrets.query}#{secrets.fragment}"

      redacted = HalC2.ProjectClones.redact(url)

      redacted == "#{scheme}://#{host}.com/#{path}.git" and
        HalC2.ProjectClones.redact(redacted) == redacted
    end
  end

  property "an address without credentials is unchanged" do
    forall {host, path} <- {word(), word()} do
      url = "https://#{host}.com/#{path}"
      HalC2.ProjectClones.redact(url) == url
    end
  end
end
