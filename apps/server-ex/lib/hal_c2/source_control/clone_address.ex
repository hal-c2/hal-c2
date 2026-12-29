defmodule HalC2.SourceControl.CloneAddress do
  @moduledoc """
  The address of the same repository over the protocol the user chose, for a clone of an
  address they gave rather than of a repository looked up on its host.

  Only an address that is sure to name the same repository is made. One that could name
  another (a port of its own, a path from the server's root) is refused with the reason, for
  the user to enter the right address. A sign-in in the address is left behind: it is for
  the protocol it was written for.
  """

  # Hosts that only speak SSH, and the one each serves HTTPS on.
  @ssh_only %{
    "ssh.github.com" => "github.com",
    "altssh.gitlab.com" => "gitlab.com",
    "ssh.bitbucket.org" => "bitbucket.org",
    "altssh.bitbucket.org" => "bitbucket.org"
  }

  @host ~S"(\[[0-9a-f:.]+\]|[^\[\]/?#:@\\\s]+)"

  # The repository's path before a page of one of its branches or files, by host. The
  # client suggests the folder by the same rules (`repositoryOfPage` in
  # packages/client-runtime/src/operations/projects.ts).
  @forgejo_ref "src/(?:branch|tag|commit)"
  @pages [
    {~S"\A(?:www\.)?github\.com\z", ~S"\A(/[^/]+/[^/]+)/(?:tree|blob)/[^/]"},
    {~S"\Abitbucket\.org\z", ~S"\A(/[^/]+/[^/]+)/src/[^/]"},
    {~S"\A(?:codeberg\.org|(?:forgejo|gitea)\..+)\z",
     ~S"\A(?!.*\.git/?\z)(/[^/]+/[^/]+)/" <> @forgejo_ref <> "/[^/]"},
    {~S"\Agitlab\.", ~S"\A((?:/[^/]+){2,}?)/-/(?:tree|blob)/[^/]"},
    # GitLab runs on hosts of any name, and `-` is never a group or a repository there.
    {"",
     ~S"\A(?!.*\.git/?\z)(?!.*/" <>
       @forgejo_ref <> ~S"/)((?:/[^/]+){2,}?)/-/(?:tree|blob)/[^/]"}
  ]

  @doc """
  The address of the repository whose branch or file page `address` is, as a browser shows
  it, and any other address as it is. Only a page's path that is no repository's on its host
  counts, so what git can clone reaches it unchanged.
  """
  @spec repository(String.t()) :: String.t()
  def repository(address) do
    url = ~r"\A(https?://(?:[^/?#]*@)?(\[[^\]/?#]*\]|[^/?#:@]+)(?::\d*)?)(/[^?#]*)"i

    with [_, origin, host, path] <- Regex.run(url, String.trim(address)),
         {_, page} <- Enum.find(@pages, fn {known, _} -> host =~ Regex.compile!(known, "i") end),
         [_, repository] <- Regex.run(Regex.compile!(page), path) do
      origin <> repository
    else
      _ -> address
    end
  end

  @doc "`address` over `protocol`. As it is for `auto` or none, or when it is already one."
  @spec over(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def over(address, protocol) when protocol in ["ssh", "https"] do
    case {parse(String.trim(address)), protocol} do
      {nil, _} -> refuse(protocol, "it is not an address HAL-C2 can read")
      {{:https, _, _, _}, "https"} -> {:ok, address}
      {{form, _, _, _}, "ssh"} when form in [:ssh, :scp] -> {:ok, address}
      {{:https, host, port, path}, "ssh"} -> ssh(host, port, path)
      {{form, host, port, path}, "https"} -> https(form, host, port, path)
    end
  end

  def over(address, _protocol), do: {:ok, address}

  # The form, the host in lowercase, the port or nil, and the path as it is written. The
  # path of a URL starts with its `/`.
  defp parse(address) do
    url = ~r"\A(https?|ssh)://(?:[^/?#]*@)?#{@host}(?::(\d*))?(/.+)\z"i
    # ssh's own form: not a Windows drive (one letter) nor a remote helper (`helper::`).
    scp = ~r"\A(?:[^\[/@:\s]+@)?(?!.:)#{@host}:(?!:|//)(.+)\z"i

    case {Regex.run(url, address), Regex.run(scp, address)} do
      {[_, scheme, host, port, path], _} ->
        scheme = String.downcase(scheme)
        form = if scheme == "ssh", do: :ssh, else: :https
        default = %{"ssh" => "22", "https" => "443", "http" => "80"}[scheme]
        {form, String.downcase(host), if(port not in ["", default], do: port), path}

      {nil, [_, host, path]} ->
        {:scp, String.downcase(host), nil, path}

      _ ->
        nil
    end
  end

  defp ssh(host, port, path) do
    names = String.split(path, "/", trim: true)

    cond do
      port -> refuse("ssh", "it has a port of its own")
      path =~ ~r/[?#]/ -> refuse("ssh", "it has more than the repository's path")
      names == [] -> refuse("ssh", "it names no repository")
      azure = azure_organization(host) -> azure_ssh(azure, names)
      # Git reads escapes in the path of a URL only.
      path =~ "%" -> {:ok, "ssh://git@#{host}/#{Enum.join(names, "/")}"}
      true -> {:ok, "git@#{host}:#{Enum.join(names, "/")}"}
    end
  end

  # Azure DevOps names one repository differently over SSH. Its older hosts name the
  # organization.
  defp azure_organization("dev.azure.com"), do: :in_path

  defp azure_organization(host) do
    with [_, organization] <- Regex.run(~r/\A([^.]+)\.visualstudio\.com\z/, host),
         do: organization,
         else: (_ -> nil)
  end

  defp azure_ssh(:in_path, [organization | names]),
    do: azure_ssh("git@ssh.dev.azure.com", organization, names)

  defp azure_ssh(organization, [collection | names]) when collection == "DefaultCollection",
    do: azure_ssh(organization, names)

  defp azure_ssh(organization, names),
    do: azure_ssh("#{organization}@vs-ssh.visualstudio.com", organization, names)

  # A project's first repository has the project's name, and an address without it.
  defp azure_ssh(at, organization, ["_git", name]),
    do: {:ok, "#{at}:v3/#{organization}/#{name}/#{name}"}

  defp azure_ssh(at, organization, [project, "_git", name]),
    do: {:ok, "#{at}:v3/#{organization}/#{project}/#{name}"}

  defp azure_ssh(_at, _organization, _names),
    do: refuse("ssh", "it is not the address of an Azure DevOps repository")

  defp https(form, host, port, path) do
    names = String.split(path, "/", trim: true)

    cond do
      host in ["ssh.dev.azure.com", "vs-ssh.visualstudio.com"] -> azure_https(host, names)
      web = @ssh_only[host] -> {:ok, web(web, form, names)}
      port -> refuse("https", "it has a port of its own")
      names == [] -> refuse("https", "it names no repository")
      form == :scp and String.starts_with?(path, "/") -> server_folder()
      String.starts_with?(hd(names), "~") -> server_folder()
      path =~ ~r/[?#]/ and form == :ssh -> refuse("https", "it has a ? or # in its path")
      true -> {:ok, web(host, form, names)}
    end
  end

  defp server_folder, do: refuse("https", "it names a folder on the server")

  # Azure DevOps reads escapes in ssh's own form too.
  defp azure_https("ssh.dev.azure.com", ["v3", organization, project, name]),
    do: {:ok, web("dev.azure.com", :ssh, [organization, project, "_git", name])}

  defp azure_https("vs-ssh.visualstudio.com", ["v3", organization, project, name]),
    do: {:ok, web("#{organization}.visualstudio.com", :ssh, [project, "_git", name])}

  defp azure_https(_host, _names),
    do: refuse("https", "it is not the address of an Azure DevOps repository")

  # A path in ssh's own form has no escapes, so its `%` is a character of the name.
  defp web(host, form, names) do
    plain = if form == :scp, do: ~c"!$&'()*+,;=:@", else: ~c"!$&'()*+,;=:@%"

    path =
      Enum.map_join(
        names,
        "/",
        &URI.encode(&1, fn c -> URI.char_unreserved?(c) or c in plain end)
      )

    "https://#{host}/#{path}"
  end

  defp refuse(protocol, why) do
    name = String.upcase(protocol)

    {:error,
     "This address cannot be switched to #{name}: #{why}. Enter the repository's #{name} address instead."}
  end
end
