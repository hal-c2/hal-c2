defmodule HalC2.GitHubOddHostPropTest do
  @moduledoc """
  The hosts `HalC2.GitHub.gh/3` lets a call name. gh picks the token by how a host ends
  and then writes the host into an address (`https://api.<host>/`), so the law is about
  that address:

  - a host gh is started for is the host its address names, whatever characters it is
    made of, by a repository (`host/owner/name`) or by `--hostname`;
  - a plain host name, with or without a port, is never refused.

  gh is set to a command that does not exist: a call that would have started it answers
  `:missing`, one refused before that answers `:failed`.
  """

  use ExUnit.Case, async: false
  use PropCheck

  @chars ~w(a b 0 - _ . : # ? @ % \\ [ ] é) ++ [" ", "\t", "\n"]

  setup do
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, "hal-c2-prop-no-gh")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)
    end)
  end

  property "gh is only started for a host its address names" do
    forall {host, way} <- {odd_host(), way()} do
      started? = started?(way, host)

      (not started? or names_itself?(host))
      |> when_fail(IO.puts("gh was started for #{inspect(host)}"))
      |> collect(started?)
    end
  end

  property "a plain host name is never refused" do
    forall {host, way} <- {plain_host(), way()} do
      started?(way, host) |> when_fail(IO.puts("#{inspect(host)} was refused"))
    end
  end

  defp started?(way, host) do
    args =
      case way do
        :view -> ["repo", "view", "#{host}/o/n", "--json", "url"]
        :create -> ["repo", "create", "#{host}/o/n", "--private"]
        :repo -> ["pr", "list", "--repo", "#{host}/o/n"]
        :repo_glued -> ["pr", "list", "--repo=#{host}/o/n"]
        :short -> ["pr", "list", "-R", "#{host}/o/n"]
        :short_glued -> ["pr", "list", "-R#{host}/o/n"]
        :short_equals -> ["pr", "list", "-R=#{host}/o/n"]
        :hostname -> ["api", "user", "--hostname", host]
        :hostname_glued -> ["api", "user", "--hostname=#{host}"]
      end

    match?({:error, {:missing, _}}, HalC2.GitHub.gh(nil, args))
  end

  # The host the address gh builds names, read the way a browser would.
  defp names_itself?(host) do
    name = String.replace(host, ~r/:\d+\z/, "")

    case URI.new("https://api.#{host}/") do
      {:ok, %URI{host: named, userinfo: nil, query: nil, fragment: nil, path: "/"}} ->
        named == "api." <> name

      _ ->
        false
    end
  end

  defp way do
    oneof([
      :view,
      :create,
      :repo,
      :repo_glued,
      :short,
      :short_glued,
      :short_equals,
      :hostname,
      :hostname_glued
    ])
  end

  # Pieces of real host names with odd characters among them, more often than not one
  # that ends as GitHub's own do.
  defp odd_host do
    piece = frequency([{3, elements(["evil.com", "acme", "user", "443"])}, {4, elements(@chars)}])

    let {pieces, ending} <-
          {resize(6, non_empty(list(piece))),
           elements([".ghe.com", "ghe.com", ".github.com", ""])} do
      Enum.join(pieces) <> ending
    end
  end

  defp plain_host do
    label = elements(["ghe", "github", "acme-corp", "my_host", "x", "10"])

    let {labels, port} <-
          {resize(4, non_empty(list(label))), elements(["", ":443", ":8443"])} do
      Enum.join(labels, ".") <> port
    end
  end
end
