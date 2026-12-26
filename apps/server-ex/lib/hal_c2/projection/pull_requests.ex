defmodule HalC2.Projection.PullRequests do
  @moduledoc """
  A thread's pull request links, as far as the shell needs them.

  Older thread payloads stored a single `linkedPullRequest`; `of/1` turns it into a
  one-element link list. An explicit `pullRequests` array, even an empty one, wins.
  """

  import HalC2.Projection.JS, only: [epoch_ms: 1, get: 2, json: 1, trim: 1]

  require Logger

  @doc """
  The thread's links. A stored `pullRequests` that is not a list reads as no links,
  and a link that is not `link?/1` is left out, so no reader crashes on a malformed
  record; the first such read of a thread logs a warning. Readers that must see every
  link check `readable?/1` on `stored/1` instead.
  """
  @spec of(map) :: [map]
  def of(thread) do
    links = stored(thread)

    if readable?(links) do
      links
    else
      warn_malformed(thread)
      if is_list(links), do: Enum.filter(links, &link?/1), else: []
    end
  end

  @doc "Whether stored links `links` are a list of readable links (`link?/1`)."
  @spec readable?(term) :: boolean
  def readable?(links), do: is_list(links) and Enum.all?(links, &link?/1)

  @doc """
  Whether `link` has what every reader needs of it: a `host` and `repository` string,
  an `authority` string if any, and a `number`, an integer or its decimal digits as a
  string (`normalize/1` keys on them, both forms alike). The one check for a stored
  link.
  """
  @spec link?(term) :: boolean
  def link?(link) when is_map(link) do
    authority = get(link, "authority")

    is_binary(get(link, "host")) and is_binary(get(link, "repository")) and
      (is_nil(authority) or is_binary(authority)) and is_integer(number(get(link, "number")))
  end

  def link?(_link), do: false

  @doc """
  The `pullRequests` a writer stores once it changed the thread's links it read
  (`of/1`) into `links`: them, then every stored object `of/1` left out, as it was. A
  writer owns only what it can read, so a best-effort read never becomes the stored
  list. A stored value that is not an object carries no link to keep: the write
  leaves it out, and the thread reads whole again.
  """
  @spec store(map, [map]) :: [map]
  def store(thread, links) do
    case stored(thread) do
      stored when is_list(stored) -> links ++ Enum.filter(stored, &(is_map(&1) and not link?(&1)))
      _ -> links
    end
  end

  @doc """
  The short name of `link`, as its host writes it: `repository!number` for a GitLab
  merge request, `repository#number` otherwise. A link without a `host` is known by
  its `url`.
  """
  @spec name(map) :: String.t()
  def name(link), do: "#{get(link, "repository")}#{sigil(link)}#{get(link, "number")}"

  @doc "What `link`'s host writes before its number: `!` on GitLab, `#` elsewhere."
  @spec sigil(map) :: String.t()
  def sigil(link), do: if(gitlab?(link), do: "!", else: "#")

  @doc "Whether `link` is a GitLab merge request. A self-managed GitLab is known by its link."
  @spec gitlab?(map) :: boolean
  def gitlab?(link) do
    HalC2.PullRequests.host_kind(get(link, "host")) == "gitlab" or
      String.match?(get(link, "url") || "", ~r{/-/merge_requests/\d+(?:[/?#]|$)})
  end

  # A link's number as an integer: older payloads stored its decimal digits.
  defp number(number) when is_binary(number) do
    if number =~ ~r/\A[0-9]+\z/, do: String.to_integer(number), else: number
  end

  defp number(number), do: number

  # Once per thread per MC run: a malformed record is read on every row build.
  defp warn_malformed(thread) do
    key = {__MODULE__, :malformed, get(thread, "id")}

    unless :persistent_term.get(key, false) do
      HalC2.PersistentTerm.put(key, true)

      Logger.warning(
        "thread #{inspect(get(thread, "id"))} has malformed pull request links; reading them as none"
      )
    end
  end

  @doc """
  The thread's links as stored, malformed or not: its `pullRequests` value, or the
  legacy `linkedPullRequest` as a one-element list.
  """
  @spec stored(map) :: term
  def stored(thread) do
    case Map.fetch(thread, "pullRequests") do
      {:ok, links} ->
        json(links)

      :error ->
        case get(thread, "linkedPullRequest") do
          nil ->
            []

          linked when not is_map(linked) ->
            [linked]

          linked ->
            [
              linked
              |> legacy_key()
              |> Map.merge(%{
                "url" => get(linked, "url"),
                "source" => "manual",
                "linkedAt" => "1970-01-01T00:00:00.000Z",
                "snapshot" => nil,
                "stack" => nil
              })
            ]
        end
    end
  end

  @finished_kept 20

  @doc """
  The links a sidebar row carries: every unfinished one, and the #{@finished_kept}
  finished (merged or closed, with the time the host recorded) ones that most recently were linked or finished, but no
  finished tombstone. The thread itself keeps every link; a row is broadcast on every
  change, so it stays bounded however many pull requests a thread finishes. Unfinished
  links stay unbounded: they are the ones a thread acts on, and stack syncing reads their
  tombstones from the row. A merge or close the host has not timed yet (`untimed?/1`) is
  unfinished here: `HalC2.PullRequests.Sync` reads it again from the row until it is. Returns the links in their order, and what a row says of those left out: nothing
  when none are, else how many (`pullRequestsOmitted`) and a number that changes with
  which they are (`pullRequestsOmittedId`), by which a reader that looked them up in the
  thread knows to look again.
  """
  @spec for_row(term) :: {[map], map}
  # `links` are the stored ones (`stored/1`), which can be malformed: not a list, or a
  # list with a link that is not `link?/1`. The row keeps the readable links and counts
  # the rest as left out, so readers that must see every link
  # (`HalC2.PullRequests.linked_threads/1`) read the thread instead of trusting the row,
  # and the stream server never crashes building it.
  def for_row(links) when is_list(links) do
    {readable, unreadable} = Enum.split_with(links, &link?/1)
    {row, omitted} = bound(readable)

    # What names a link, unparsed: this runs on every row build.
    names =
      Enum.map(omitted, &Map.take(&1, ~w(host authority repository number url source linkedAt)))

    {row, omission(length(omitted) + length(unreadable), names)}
  end

  def for_row(_links), do: {[], omission(1, [])}

  defp omission(0, _names), do: %{}

  defp omission(count, names),
    do: %{
      "pullRequestsOmitted" => count,
      "pullRequestsOmittedId" => :erlang.phash2(names, 4_294_967_296)
    }

  defp bound(links) do
    indexed = Enum.with_index(links)

    kept =
      indexed
      |> Enum.filter(fn {link, _} ->
        finished?(link) and get(link, "source") != "stack-dismissed"
      end)
      # Links of the same moment: the one linked later counts as more recent.
      |> Enum.sort_by(fn {link, index} -> {recency(link), index} end, :desc)
      |> Enum.take(@finished_kept)
      |> MapSet.new(fn {_, index} -> index end)

    {row, omitted} =
      Enum.split_with(indexed, fn {link, index} ->
        not finished?(link) or MapSet.member?(kept, index)
      end)

    {Enum.map(row, &elem(&1, 0)), Enum.map(omitted, &elem(&1, 0))}
  end

  defp finished?(link) do
    snapshot = get(link, "snapshot") || %{}
    get(snapshot, "state") in ["merged", "closed"] and not untimed?(snapshot)
  end

  @doc """
  Whether a link's host `snapshot` says it merged or closed but not when: a merge
  Bitbucket has not timed yet (upstream #19937). Such a link is read again until the time
  arrives, and holds its thread from settling (`HalC2.Orchestration.Settlement`).
  """
  @spec untimed?(map | nil) :: boolean
  def untimed?(nil), do: false

  def untimed?(snapshot) do
    case get(snapshot, "state") do
      "merged" -> get(snapshot, "mergedAt") == nil
      "closed" -> get(snapshot, "closedAt") == nil
      _ -> false
    end
  end

  @doc """
  Whether `link`'s open pull request has checks still to finish: some run
  (`checks_running?/1`), or the agent pushed (`pushedAt`) and no read has begun since,
  so what the link shows may be the commit before (upstream #33214). One never read, that
  its host refuses, or whose commits never had a check, is not known to have any.
  """
  @spec checks_awaited?(map) :: boolean
  def checks_awaited?(%{"snapshot" => %{"state" => "open"} = snapshot} = link),
    do:
      link["accessRefused"] == nil and
        ((is_binary(link["pushedAt"]) and checked?(snapshot)) or checks_running?(snapshot))

  def checks_awaited?(_link), do: false

  defp checked?(snapshot),
    do:
      is_binary(snapshot["checksState"]) or is_binary(snapshot["checksSeenHead"]) or
        snapshot["checksDue"] == true

  # `checksState` alone cannot say: "failing" hides the checks still running, and
  # "pending" counts one that waits on a person's approval. A read that knows better
  # says so (`with_running/2`). A new commit whose checks are not listed yet has them
  # coming when the one before had some (`checksDue`).
  defp checks_running?(%{"checksRunning" => running}) when is_boolean(running), do: running

  defp checks_running?(snapshot),
    do: snapshot["checksState"] == "pending" or snapshot["checksDue"] == true

  @doc """
  `summary`, a host's read of a pull request, with `checksRunning` where its
  `checksState` misses it, by `statuses`, the `PullRequestCheckStatus` of every check:
  true while one runs beside a failed one, false when all that is left waits for a
  person's approval. Once they pass, `checksPassed` is how many did, left out from a
  hundred on, where a host's read of them may have stopped short.
  """
  @spec with_running(map, [String.t()]) :: map
  def with_running(summary, statuses) do
    cond do
      "pending" in statuses and summary["checksState"] != "pending" ->
        Map.put(summary, "checksRunning", true)

      summary["checksState"] == "pending" and "action-required" in statuses and
          "pending" not in statuses ->
        Map.put(summary, "checksRunning", false)

      summary["checksState"] == "passing" ->
        case Enum.count(statuses, &(&1 == "success")) do
          count when count in 1..99 -> Map.put(summary, "checksPassed", count)
          _ -> summary
        end

      true ->
        summary
    end
  end

  # A read begun sooner than this after a push may not show it yet.
  @push_lag_ms 10_000

  @doc """
  Whether a read of the host that began at `read_at` (ms) shows what the agent pushed to
  `link` (`pushedAt`), so the mark is over; false for a link without one.
  """
  @spec push_read?(map, integer | nil) :: boolean
  def push_read?(%{"pushedAt" => at}, read_at) when is_binary(at) and is_integer(read_at),
    do: read_at - (epoch_ms(at) || 0) >= @push_lag_ms

  def push_read?(_link, _read_at), do: false

  # ISO timestamps sort as strings; the later of when it was linked and when it finished.
  defp recency(link) do
    snapshot = get(link, "snapshot") || %{}

    [get(link, "linkedAt"), get(snapshot, "mergedAt"), get(snapshot, "closedAt")]
    |> Enum.filter(&is_binary/1)
    |> Enum.max(fn -> "" end)
  end

  @doc "Links a user sees: every one but the tombstones of unlinked stack layers."
  @spec visible([map]) :: [map]
  def visible(links), do: Enum.reject(links, &(get(&1, "source") == "stack-dismissed"))

  @doc """
  A link's identity: `host`, `repository` and `number`, the repository as keys spell it
  (`HalC2.RepositoryKey.path/1`), with a Forgejo port recovered from the link's URL.
  """
  @spec normalize(map) :: map
  def normalize(link) do
    repository = link |> get("repository") |> trim() |> HalC2.RepositoryKey.path()
    number = number(get(link, "number"))
    parsed = parse_change_request_url(get(link, "url"))

    authority =
      get(link, "authority") ||
        if(parsed && parsed.repository == repository && parsed.number == number,
          do: parsed[:authority]
        )

    normalize_key(%{
      host: get(link, "host"),
      authority: authority,
      repository: repository,
      number: number
    })
  end

  @doc "A link's identity as one string, `host/repository#number`."
  @spec key(map) :: String.t()
  def key(link) do
    %{"host" => host, "repository" => repository, "number" => number} = normalize(link)
    "#{host}/#{repository}##{number}"
  end

  @doc """
  The URL of pull request `number` in the same repository as `url`, or `nil`.
  """
  @spec sibling_url(String.t(), integer) :: String.t() | nil
  def sibling_url(url, number) do
    with %{repository: repository} <- parse_change_request_url(url),
         true <- is_integer(number) and number > 0,
         {:ok, uri} <- URI.new(url),
         depth = length(String.split(repository, "/")),
         rest = uri.path |> String.split("/") |> Enum.drop(depth + 1) |> Enum.join("/"),
         [_, route] <-
           Regex.run(~r{^(-/merge_requests|pulls?|pull-requests|pullrequest)/\d+(?:/|\z)}u, rest) do
      URI.to_string(%{uri | path: "/#{repository}/#{route}/#{number}", query: nil, fragment: nil})
    else
      _ -> nil
    end
  end

  @doc "The link key of a `linkedPullRequest` from a payload older than `pullRequests`."
  @spec legacy_key(map) :: map
  # Legacy Azure selectors omit the organization and project; recover them from the URL.
  def legacy_key(linked) do
    url = get(linked, "url")
    number = get(linked, "number")
    parsed = parse_change_request_url(url)

    if parsed != nil and parsed.number == number and
         (Map.has_key?(parsed, :authority) or
            String.starts_with?(
              canonical_repository_key("#{parsed.host}/#{parsed.repository}"),
              "dev.azure.com/"
            )) do
      normalize_key(parsed)
    else
      host =
        case is_binary(url) && URI.new(url) do
          {:ok, %URI{host: host}} when is_binary(host) -> host
          {:ok, _} -> ""
          _ -> "unknown"
        end

      host = host |> trim() |> String.downcase()

      %{
        "host" => if(host == "", do: "unknown", else: host),
        "repository" => legacy_repository(get(linked, "repository")),
        "number" => number
      }
    end
  end

  @doc """
  `legacy_key/1` of a `linkedPullRequest` a reader can read (`link?/1`), else nil. A
  legacy link with no repository is kept as it is, but nothing keys on it.
  """
  @spec legacy_link(term) :: map | nil
  def legacy_link(linked) when is_map(linked) do
    key = legacy_key(linked)
    if link?(key), do: key
  end

  def legacy_link(_linked), do: nil

  # A legacy link without a repository string stays unreadable (`link?/1`).
  defp legacy_repository(repository) when is_binary(repository),
    do: repository |> trim() |> HalC2.RepositoryKey.path()

  defp legacy_repository(_repository), do: nil

  defp normalize_key(key) do
    canonical =
      canonical_repository_key(
        "#{(key[:authority] || key.host) |> trim() |> String.downcase()}/#{key.repository |> trim() |> HalC2.RepositoryKey.path()}"
      )

    [host, repository] = String.split(canonical, "/", parts: 2)
    %{"host" => host, "repository" => repository, "number" => key.number}
  end

  # GitCafe has no self-hosted installs: these are all its hosts.
  @gitcafe_hosts ~w(git.cafe staging.git.cafe)

  @doc "The host, repository and number behind a change request URL, or `nil`."
  @spec parse_change_request_url(String.t()) :: map | nil
  def parse_change_request_url(url) do
    with true <- is_binary(url),
         {:ok, %URI{scheme: scheme, host: host} = uri}
         when scheme in ["http", "https"] and is_binary(host) <-
           URI.new(url) do
      host = HalC2.RepositoryKey.host_name(host)
      path = uri.path || "/"

      github =
        host_of?(host, "github.com", "github") &&
          Regex.run(~r{^/([^/]+/[^/]+)/pull/([0-9]+)(?:/|\z)}u, path)

      # GitCafe's own address is /pull/<n>; /pulls/<n> redirects to it (upstream #23899).
      gitcafe =
        host in @gitcafe_hosts &&
          Regex.run(~r{^/([^/]+/[^/]+)/pulls?/([0-9]+)(?:/|\z)}u, path)

      cond do
        # Two servers on one host are told apart by the port, where there is one.
        github ->
          with %{} = link <- claim(host, github),
               server when server != host <- authority(uri),
               do: Map.put(link, :authority, server),
               else: (_ -> claim(host, github))

        gitcafe ->
          claim(host, gitcafe)

        match = Regex.run(~r{^/([^/]+(?:/[^/]+)+)/pulls/([0-9]+)(?:/|\z)}u, path) ->
          with %{} = link <- claim(host, match), do: Map.put(link, :authority, authority(uri))

        match = Regex.run(~r{^/([^/]+(?:/[^/]+)+)/-/merge_requests/([0-9]+)(?:/|\z)}u, path) ->
          claim(host, match)

        host_of?(host, "bitbucket.org", "bitbucket") ->
          claim(host, Regex.run(~r{^/([^/]+/[^/]+)/pull-requests/([0-9]+)(?:/|\z)}u, path))

        host_of?(host, "dev.azure.com", nil) or String.ends_with?(host, ".visualstudio.com") ->
          claim(
            host,
            Regex.run(~r{^/((?:[^/]+/)*_git/[^/]+)/pullrequest/([0-9]+)(?:/|\z)}u, path)
          )

        # Azure DevOps Server runs on any host, known by its path; the port tells
        # two servers on one host apart (upstream #14626).
        match = Regex.run(~r{^/((?:[^/]+/)*_git/[^/]+)/pullrequest/([0-9]+)(?:/|\z)}u, path) ->
          with %{} = link <- claim(host, match), do: Map.put(link, :authority, authority(uri))

        true ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp host_of?(host, apex, label) do
    host == apex or String.ends_with?(host, "." <> apex) or
      (label != nil and label in String.split(host, "."))
  end

  defp claim(host, [_, repository, digits]) do
    number = String.to_integer(digits)

    if repository != "" and number > 0 and number <= 9_007_199_254_740_991,
      do: %{host: host, repository: HalC2.RepositoryKey.path(repository), number: number}
  end

  defp claim(_host, nil), do: nil

  # The port only when it is not the scheme's default; an IPv6 host has brackets only
  # beside one.
  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    host = HalC2.RepositoryKey.host_name(host)

    if port == nil or port == URI.default_port(scheme),
      do: host,
      else: "#{HalC2.RepositoryKey.url_host(host)}:#{port}"
  end

  @doc """
  A repository's key (`HalC2.RepositoryKey.of/1`) with Azure DevOps' older addresses
  written as its `dev.azure.com` one.
  """
  @spec canonical_repository_key(String.t()) :: String.t()
  def canonical_repository_key(key) do
    key
    |> String.replace(
      ~r{^(?:ssh\.dev\.azure\.com|vs-ssh\.visualstudio\.com)/v3/([^/]+)/([^/]+)/([^/]+)\z}u,
      "dev.azure.com/\\1/\\2/_git/\\3"
    )
    |> String.replace(
      ~r{^([^.]+)\.visualstudio\.com/(?:defaultcollection/)?([^/]+)/_git/([^/]+)\z}u,
      "dev.azure.com/\\1/\\2/_git/\\3"
    )
  end
end
