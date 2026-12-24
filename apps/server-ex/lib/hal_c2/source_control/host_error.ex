defmodule HalC2.SourceControl.HostError do
  @moduledoc """
  A code host's refusal (GitHub, GitLab, Bitbucket, through git, `gh`, `glab` or
  their HTTP APIs) named for what it is, so the user is told one fixed sentence and
  whether trying again could help instead of the host's own text.

  Only phrases the hosts and their CLIs print are matched; a bare "not found" is not,
  as git says it of a missing repository too.
  """

  @type kind ::
          :authentication
          | :rate_limited
          | :pull_request_not_found
          | :merge_request_not_found
          | :repository_not_found
  @type t :: %{kind: kind(), message: String.t(), retryable: boolean()}

  @messages %{
    authentication: "Authentication failed.",
    rate_limited: "API rate limit exceeded.",
    pull_request_not_found: "Pull request not found.",
    merge_request_not_found: "Merge request not found.",
    repository_not_found: "Repository or branch not found."
  }

  @patterns [
    authentication:
      ~r/authentication failed|not logged in|gh auth login|glab auth login|no oauth token|invalid_grant|unauthorized/i,
    rate_limited:
      ~r/api rate limit|rate limit exceeded|secondary rate limit|too many requests|http 429/i,
    merge_request_not_found: ~r/merge request not found|404 merge request/i,
    pull_request_not_found:
      ~r/could not resolve to a pullrequest|no pull requests found for branch|pull request not found/i
  ]

  @doc "The host error `text` (a CLI's or git's stderr, an API's message) says, or nil."
  @spec classify(String.t() | nil) :: t() | nil
  def classify(text) when is_binary(text) do
    Enum.find_value(@patterns, fn {kind, pattern} -> if text =~ pattern, do: of(kind) end)
  end

  def classify(_), do: nil

  @doc """
  The error for a `HalC2.GitHub.gh/3` failure reason (`:unauthenticated`,
  `:rate_limited`, `:not_found`), or nil for any other.
  """
  @spec of_reason(atom()) :: t() | nil
  def of_reason(:unauthenticated), do: of(:authentication)
  def of_reason(:rate_limited), do: of(:rate_limited)
  def of_reason(:not_found), do: of(:pull_request_not_found)
  def of_reason(_), do: nil

  @doc """
  `of_reason/1` for creating a pull request, where no pull request exists yet to be
  missing: a `:not_found` there is the base repository or head branch that gh could
  not resolve.
  """
  @spec of_create_reason(atom()) :: t() | nil
  def of_create_reason(:not_found), do: of(:repository_not_found)
  def of_create_reason(reason), do: of_reason(reason)

  # A rate limit passes; a refused sign-in or a missing request stays as it is
  # until the user does something about it.
  defp of(kind), do: %{kind: kind, message: @messages[kind], retryable: kind == :rate_limited}
end
