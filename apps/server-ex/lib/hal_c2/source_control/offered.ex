defmodule HalC2.SourceControl.Offered do
  @moduledoc """
  Which hosting providers this MC offers when a project is added or published: a switch
  per kind in the setting `offeredSourceControlProviders` (`%{"gitlab" => true}`).

  A kind the user has not switched is offered when it is GitHub, or already in use here:
  a login is saved for it, or a project of this MC is on such a host. So an MC from
  before the switches keeps offering what its user works with. The switch decides only
  the offer: a repository is cloned by its URL from any host, and a project keeps its
  pull requests whatever its host's switch says.
  """

  alias HalC2.PullRequests

  @key "offeredSourceControlProviders"

  @doc "The hosts `HalC2.SourceControl.discover/1` found, each with whether it is `offered`."
  @spec mark([map]) :: [map]
  def mark(providers) do
    switches = switches(HalC2.Settings.settings())
    on_projects = project_kinds()

    for %{"kind" => kind} = provider <- providers do
      in_use? = kind == "github" or kind in on_projects or login?(kind)
      Map.put(provider, "offered", Map.get(switches, kind, in_use?))
    end
  end

  @doc "What makes the switches a write changes from `stored` unusable, or `:ok`."
  @spec validate(map, map) :: :ok | {:error, String.t()}
  def validate(settings, stored) do
    switches = settings[@key]

    if switches in [nil, stored[@key]] or
         (is_map(switches) and Enum.all?(Map.values(switches), &is_boolean/1)),
       do: :ok,
       else: {:error, "The offered source control hosts are not each on or off."}
  end

  # One edited by hand into something else is no choice.
  defp switches(%{@key => %{} = switches}),
    do: Map.filter(switches, fn {_kind, on} -> is_boolean(on) end)

  defp switches(_settings), do: %{}

  # GitHub is offered anyway, and the MC saves logins for no other host.
  defp login?("bitbucket"), do: HalC2.SourceControl.bitbucket_configured?("bitbucket.org")
  defp login?(_kind), do: false

  # By the remote each project was stored with, so no checkout is read.
  defp project_kinds do
    for {_key, {"project", project}} <-
          HalC2.Shell.query(mc: :local, kind: "project", present: "repositoryIdentity"),
        project["deletedAt"] == nil,
        url = project["repositoryIdentity"]["locator"]["remoteUrl"],
        %{kind: kind} <- [url |> PullRequests.parse_remote() |> PullRequests.resolve_ssh_alias()],
        uniq: true,
        do: kind
  end
end
