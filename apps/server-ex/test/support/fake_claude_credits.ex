defmodule HalC2.Test.FakeClaudeCredits do
  @moduledoc """
  Anthropic's side of Claude's banked resets, on loopback: `start/2` serves the usage read
  and the claim for a saved login it writes under `dir`, and points this MC at both.

  A claim is counted once per `request_id`, as Anthropic does: a repeat gets the first
  answer and spends nothing. A `reset` clears the windows its grant names in what the fake
  `claude` reports (`FAKE_CLAUDE_REFILLED`).
  """

  alias HalC2.Test.FakeHttp

  @token "sk-ant-oat-private"
  @organization "org-private"

  @doc "What must never reach a log, an error or a client."
  def private, do: [@token, @organization]

  @doc "A banked reset as Anthropic lists it: `kind` is `weekly`, `session`, `full` or `fable`."
  def grant(id, kind, left, ends_at \\ "2099-01-01T00:00:00Z") do
    clears =
      %{
        "session" => ["five_hour"],
        "weekly" => ["seven_day"],
        "fable" => ["model_scoped"],
        "full" => ["five_hour", "seven_day"]
      }[kind]

    %{"id" => id, "resets_left" => left, "usable_now" => true, "ends_at" => ends_at}
    |> Map.merge(%{"clears" => clears, "gives_back_weekly" => kind == "fable"})
  end

  @doc """
  Serves `grants` and returns the fake. It sets `CLAUDE_CONFIG_DIR`,
  `FAKE_CLAUDE_REFILLED` and `:claude_reset_credits_url`, and a host that is no Mac;
  `stop/0` clears them.
  """
  def start(dir, grants) do
    {:ok, state} = Agent.start_link(fn -> nil end)

    {url, log} =
      FakeHttp.start(%{
        "/api/oauth/usage" => &signed_in(&1, fn conn -> usage(conn, state) end),
        "/api/organizations/#{@organization}/reset_rate_limits" =>
          &signed_in(&1, fn conn -> claim(conn, state) end)
      })

    fake = %{state: state, log: log, url: url}
    bank(fake, dir, grants)
    fake
  end

  @doc "Starts over with `grants` and a login under `dir`."
  def bank(fake, dir, grants) do
    config = Path.join(dir, "claude-login")
    File.mkdir_p!(config)
    write(config, ".credentials.json", %{"claudeAiOauth" => %{"accessToken" => @token}})
    write(config, ".claude.json", %{"oauthAccount" => %{"organizationUuid" => @organization}})
    refilled = Path.join(dir, "claude-refilled")
    File.rm(refilled)

    System.put_env("CLAUDE_CONFIG_DIR", config)
    System.put_env("FAKE_CLAUDE_REFILLED", refilled)
    Application.put_env(:hal_c2, :claude_reset_credits_url, fake.url)
    Application.put_env(:hal_c2, :host_os, :other)

    Agent.update(fake.state, fn _ ->
      %{grants: grants, claims: %{}, spent: [], answers: [], refilled: refilled, hold: nil}
    end)
  end

  def stop do
    for var <- ~w(CLAUDE_CONFIG_DIR FAKE_CLAUDE_REFILLED), do: System.delete_env(var)
    Application.put_env(:hal_c2, :claude_reset_credits_url, nil)
    Application.delete_env(:hal_c2, :host_os)
  end

  @doc """
  The next claims get these answers, in order: `{status, body}` without counting the
  claim, or `:lost` for one that counts and whose answer never arrives.
  """
  def answer(fake, answers), do: Agent.update(fake.state, &%{&1 | answers: answers})

  @doc """
  Each claim tells `pid` it arrived (`{:claim, handler}`) and waits for its `:go`, then
  that it was settled (`{:claimed, handler}`); nil holds none.
  """
  def hold(fake, pid), do: Agent.update(fake.state, &%{&1 | hold: pid})

  @doc "The grant ids spent so far, oldest first."
  def spent(fake), do: Agent.get(fake.state, &Enum.reverse(&1.spent))

  @doc "The `{grant_id, request_id}` of every claim asked for, oldest first."
  def claims(fake) do
    for %{"method" => "POST", "body" => body} <- FakeHttp.requests(fake.log) do
      %{"program" => "cedar_ember", "grant_id" => grant, "request_id" => id} = JSON.decode!(body)
      {grant, id}
    end
  end

  def requests(fake), do: FakeHttp.requests(fake.log)

  defp signed_in(conn, fun) do
    if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> @token],
      do: fun.(conn),
      else: {401, %{}}
  end

  defp usage(_conn, state) do
    grants = Agent.get(state, & &1.grants)
    next = Enum.find(grants, &(&1["resets_left"] > 0))
    block = %{"eligible" => true, "grants" => grants, "next_grant_id" => next["id"]}
    {200, %{"cedar_ember" => block}}
  end

  defp claim(conn, state) do
    pid = Agent.get(state, & &1.hold)

    if pid do
      send(pid, {:claim, self()})

      receive do
        :go -> :ok
      after
        60_000 -> raise "a held claim was never let go"
      end
    end

    answer = answer_claim(conn, state)
    if pid, do: send(pid, {:claimed, self()})
    answer
  end

  defp answer_claim(conn, state) do
    %{"grant_id" => grant, "request_id" => id} = JSON.decode!(conn.assigns.fake_http_body)

    Agent.get_and_update(state, fn state ->
      case state.answers do
        [:lost | rest] ->
          {_result, state} = settle(%{state | answers: rest}, grant, id)
          {{502, %{}}, state}

        [answer | rest] ->
          {answer, %{state | answers: rest}}

        [] ->
          {result, state} = settle(state, grant, id)
          {{200, %{"result" => result}}, state}
      end
    end)
  end

  defp settle(%{claims: claims} = state, _grant, id) when is_map_key(claims, id),
    do: {claims[id], state}

  defp settle(state, grant, id) do
    case Enum.split_with(state.grants, &(&1["id"] == grant and &1["resets_left"] > 0)) do
      {[found], _others} ->
        File.write!(state.refilled, Enum.map(found["clears"], &(&1 <> "\n")), [:append])

        grants =
          for g <- state.grants,
              do: if(g["id"] == grant, do: Map.update!(g, "resets_left", &(&1 - 1)), else: g)

        claims = Map.put(state.claims, id, "reset")
        {"reset", %{state | grants: grants, claims: claims, spent: [grant | state.spent]}}

      {[], _} ->
        {"already_used", put_in(state.claims[id], "already_used")}
    end
  end

  defp write(dir, name, value), do: File.write!(Path.join(dir, name), JSON.encode!(value))
end
