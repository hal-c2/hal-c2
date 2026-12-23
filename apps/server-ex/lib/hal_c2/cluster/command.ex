defmodule HalC2.Cluster.Command do
  @moduledoc """
  `mix hal_c2.cluster` and `bin/hal-c2-service cluster`: this machine's cluster, asked of
  its running MC over HTTP with the MC's own access token.

      status                           this machine and the other members
      invite [BASE_URL] [--tailscale]  a link another machine joins with (5 minutes, once)
      join 'LINK'                      join the cluster of the machine the link is from
      remove MEMBER                    stop admitting a member (its id or label) anywhere

  The joining machine must reach the inviting MC's address: its LAN or tailnet
  address (`HAL_C2_MC_HOST`), or with `--tailscale` its Tailscale Serve name.
  A `BASE_URL` is that address by another name, such as `http://192.168.1.20:3780`: an
  http or https address with a host and nothing after its port.
  """

  @doc "Runs a subcommand and prints its outcome; exits 1 on failure."
  def main(args) do
    case command(args) do
      {:ok, text} ->
        IO.puts(text)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc "A subcommand's outcome as `{:ok, text}` or `{:error, message}`."
  def command(args) do
    with {:ok, args} <- HalC2.Paths.take_home_flags(args), do: dispatch(args)
  end

  defp dispatch([]), do: dispatch(["status"])

  defp dispatch(["status"]) do
    with {:ok, status} <- request(:get, "/api/cluster"), do: {:ok, format(status)}
  end

  defp dispatch(["invite" | args]) do
    {opts, rest} = OptionParser.parse!(args, strict: [tailscale: :boolean])
    input = %{"baseUrl" => List.first(rest), "tailscale" => opts[:tailscale] == true}

    # The MC answers once its tailnet address does, which can take a new certificate.
    timeout = 30_000 + if(opts[:tailscale], do: HalC2.TailscaleServe.longest_ms(), else: 0)

    with {:ok, %{"link" => link} = invite} <-
           request(:post, "/api/cluster/invite", input, timeout) do
      hint =
        if invite["localOnly"],
          do:
            "\nThis MC only listens on this machine; start it with HAL_C2_MC_HOST set to its LAN or tailnet address, or use --tailscale.",
          else: ""

      # Quoted, or a shell would cut the link at its first `&`.
      join = "hal-c2-service cluster join #{HalC2.Pair.shell_word(link)}"
      {:ok, "On the other machine, within 5 minutes:\n  #{join}#{hint}"}
    end
  end

  defp dispatch(["join", link]) do
    with {:ok, status} <- request(:post, "/api/cluster/join", %{"link" => link}),
         do: {:ok, format(status)}
  end

  defp dispatch(["remove", member]) do
    with {:ok, %{"members" => members}} <- request(:get, "/api/cluster"),
         {:ok, id} <- find_member(members, member),
         {:ok, _} <- request(:post, "/api/cluster/remove", %{"id" => id}) do
      {:ok, "Removed #{member}; no member admits it any more."}
    end
  end

  defp dispatch(_args),
    do:
      {:error,
       "usage: cluster [status | invite [BASE_URL] [--tailscale] | join 'LINK' | remove MEMBER]"}

  defp find_member(members, member) do
    case Enum.filter(members, &(member in [&1["id"], &1["label"]])) do
      [%{"id" => id}] -> {:ok, id}
      [] -> {:error, "No member is #{member}"}
      _ -> {:error, "More than one member is #{member}; use its id"}
    end
  end

  defp format(%{"clustered" => false, "reason" => reason}),
    do: "Not clustering: #{HalC2.Cluster.describe(reason)}"

  defp format(status) do
    me =
      "This machine: #{status["label"]} (#{status["id"]}) at #{Enum.join(status["addresses"], ", ")}"

    members =
      case status["members"] do
        [] ->
          ["No other members yet: run `invite` here and `join` on another machine."]

        members ->
          for m <- members do
            state = if m["connected"], do: "connected", else: "not connected"
            "  #{m["label"]} (#{m["id"]}): #{state}"
          end
      end

    Enum.join([me | members], "\n")
  end

  # --- the running MC ----------------------------------------------------------

  @doc "Asks this machine's running MC over HTTP: `{:ok, answer}` or `{:error, message}`."
  def request(method, path, body \\ nil, timeout \\ 30_000) do
    {:ok, _} = Application.ensure_all_started(:inets)

    with {:ok, base, token} <- mc() do
      headers = [{~c"authorization", ~c"Bearer #{token}"}]
      url = to_charlist(base <> path)

      request =
        if method == :get,
          do: {url, headers},
          else: {url, headers, ~c"application/json", JSON.encode!(body)}

      case :httpc.request(method, request, [timeout: timeout], body_format: :binary) do
        {:ok, {{_, 200, _}, _, answer}} ->
          {:ok, JSON.decode!(answer)}

        {:ok, {{_, 409, _}, _, answer}} ->
          {:error, JSON.decode!(answer)["message"]}

        {:ok, {{_, status, _}, _, answer}} ->
          {:error, "The MC answered #{status}: #{answer}"}

        {:error, _} ->
          {:error, "No MC answers at #{base}; is it running?"}
      end
    end
  end

  @doc """
  Posts to a path that answers in JSON lines (the import of a thread): `progress` is
  given each `"progress"` line as it arrives, and the last line is the answer.
  """
  def stream(path, body, timeout, progress) do
    {:ok, _} = Application.ensure_all_started(:inets)

    with {:ok, base, token} <- mc() do
      request =
        {to_charlist(base <> path), [{~c"authorization", ~c"Bearer #{token}"}],
         ~c"application/json", JSON.encode!(body)}

      options = [sync: false, stream: :self, body_format: :binary]

      case :httpc.request(:post, request, [timeout: timeout], options) do
        {:ok, ref} -> lines(ref, "", "", timeout, progress)
        {:error, _} -> {:error, "No MC answers at #{base}; is it running?"}
      end
    end
  end

  # `last` is the newest whole line, `buffer` the start of the next one.
  defp lines(ref, last, buffer, timeout, progress) do
    receive do
      {:http, {^ref, :stream_start, _}} ->
        lines(ref, last, buffer, timeout, progress)

      {:http, {^ref, :stream, data}} ->
        {complete, [rest]} = String.split(buffer <> data, "\n") |> Enum.split(-1)
        for line <- complete, %{"progress" => step} <- [JSON.decode!(line)], do: progress.(step)
        lines(ref, List.last(complete, last), rest, timeout, progress)

      {:http, {^ref, :stream_end, _}} ->
        case JSON.decode(if(buffer == "", do: last, else: buffer)) do
          {:ok, %{"message" => message}} -> {:error, message}
          {:ok, answer} -> {:ok, answer}
          {:error, _} -> {:error, "The MC stopped answering before the import was done."}
        end

      {:http, {^ref, {{_, status, _}, _, answer}}} ->
        {:error, "The MC answered #{status}: #{answer}"}

      {:http, {^ref, {:error, _}}} ->
        {:error, "The MC stopped answering before the import was done."}
    after
      timeout -> {:error, "The MC took too long to answer."}
    end
  end

  # This home's running MC over loopback, once it proves it holds the token
  # (`HalC2.Web.local_mc/2`), at the host and port its runtime record names.
  defp mc, do: HalC2.Web.local_mc()
end
