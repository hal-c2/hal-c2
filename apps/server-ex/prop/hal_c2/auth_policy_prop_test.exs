defmodule HalC2.AuthPolicyPropTest do
  @moduledoc """
  `HalC2.Auth` as the MC starts again and again, under a managed policy that lets no other
  device connect (`HalC2.ManagedPolicy.Limits.remote_refusal/1`), or without one.

  The promises modelled: a start under the policy revokes every session but the desktop
  app's own, whatever made it, and every link and invite, for good: none is back once the
  policy is gone. Under it no link or invite is made, and one written into the store from
  outside the MC pairs nobody. A start without the policy revokes nothing, and links are
  made and redeemed again. The desktop app signs in throughout.

  A link or session is named by an integer; the real credentials are in the process
  dictionary.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Auth, ManagedPolicy, Store}
  alias HalC2.Test.Policy

  @moduletag timeout: :infinity

  @desktop "the desktop app's token"
  @refused {:error, {:policy, "Acme's policy does not allow connecting from other devices."}}

  property "a policy for this machine alone unpairs every device, for good",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            Process.put(:home, HalC2.Prop.scratch_home("auth-policy"))
            Process.put(:credentials, %{})
            Process.put(:sessions, %{})
            Application.put_env(:hal_c2, :desktop_token, @desktop)
            open()
            HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            open()
            Application.delete_env(:hal_c2, :desktop_token)
            Application.delete_env(:hal_c2, :desktop_token_expires_at)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------------------

  # closed: whether the MC started under the policy. next: the next name. links: those that
  # can still be redeemed. seen: every link ever made. sessions: those that authenticate.
  # desktop: the desktop app's session, replaced as it signs in again.
  def initial_state,
    do: %{closed: false, next: 1, links: [], seen: [], sessions: [], desktop: nil}

  def command(state) do
    n = state.next

    frequency(
      [
        {3, {:call, __MODULE__, :link, [n]}},
        {1, {:call, __MODULE__, :invite, []}},
        {2, {:call, __MODULE__, :written, [n]}},
        {1, {:call, __MODULE__, :issued, [n]}},
        {2, {:call, __MODULE__, :desktop, [n]}},
        {3, {:call, __MODULE__, :start, [boolean()]}}
      ] ++
        if(state.seen == [],
          do: [],
          else: [{6, {:call, __MODULE__, :redeem, [oneof(state.seen), n]}}]
        )
    )
  end

  def precondition(state, {:call, _, :redeem, [link, n]}),
    do: link in state.seen and n == state.next

  def precondition(state, {:call, _, name, [n]}) when name != :start, do: n == state.next
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :link, [n]}),
    do: if(state.closed, do: state, else: linked(state, n))

  def next_state(state, _result, {:call, _, :written, [n]}), do: linked(state, n)

  def next_state(state, _result, {:call, _, :issued, [n]}),
    do: %{state | next: n + 1, sessions: [n | state.sessions]}

  def next_state(state, _result, {:call, _, :redeem, [link, n]}) do
    if redeemable?(state, link),
      do: %{state | next: n + 1, links: state.links -- [link], sessions: [n | state.sessions]},
      else: state
  end

  def next_state(state, _result, {:call, _, :desktop, [n]}),
    do: %{state | next: n + 1, desktop: n, sessions: [n | state.sessions -- [state.desktop]]}

  def next_state(state, _result, {:call, _, :start, [true]}),
    do: %{
      state
      | closed: true,
        links: [],
        sessions: Enum.filter(state.sessions, &(&1 == state.desktop))
    }

  def next_state(state, _result, {:call, _, :start, [false]}), do: %{state | closed: false}
  def next_state(state, _result, _call), do: state

  defp linked(state, n),
    do: %{state | next: n + 1, links: [n | state.links], seen: [n | state.seen]}

  defp redeemable?(state, link), do: not state.closed and link in state.links

  # After every command, what is listed and what authenticates is as the model has it.
  def postcondition(state, call, {answer, links, sessions}) do
    next = next_state(state, nil, call)

    answer == expected(state, call) and links == length(next.links) and
      sessions == Enum.sort(next.sessions)
  end

  defp expected(%{closed: true}, {:call, _, name, _}) when name in [:link, :invite], do: @refused

  defp expected(state, {:call, _, :redeem, [link, _]}),
    do: if(redeemable?(state, link), do: :ok, else: :error)

  defp expected(_state, _call), do: :ok

  # --- the service ------------------------------------------------------------------------

  def link(n),
    do: seen(with({:ok, link} <- Auth.create_pairing_link(%{}), do: keep(n, link["credential"])))

  # Taken back at once, so it is never listed.
  def invite do
    seen(
      with {:ok, %{"id" => id}} <- Auth.create_cluster_invite() do
        true = Auth.cluster_invite?(id)
        true = Auth.revoke_pairing_link(id)
        :ok
      end
    )
  end

  # As a command of a version without the policy writes one.
  def written(n), do: seen(keep(n, Auth.create_pairing_token(Store.path())))

  def issued(n) do
    %{token: token} = Auth.issue_session(Store.path(), "ci")
    seen(signed_in(n, token))
  end

  def redeem(link, n), do: seen(exchange(Process.get(:credentials)[link], n))
  def desktop(n), do: seen(exchange(@desktop, n))

  def start(closed) do
    HalC2.Prop.restart_service(Auth, fn -> if(closed, do: close(), else: open()) end)
    seen(:ok)
  end

  defp exchange(credential, n) do
    known = Auth.grant_known?(credential)

    case Auth.exchange(credential) do
      {:ok, access, _expires, _scopes} when known -> signed_in(n, access)
      :error when not known -> :error
      answer -> {answer, known}
    end
  end

  defp keep(n, credential) do
    Process.put(:credentials, Map.put(Process.get(:credentials), n, credential))
    :ok
  end

  defp signed_in(n, access) do
    Process.put(:sessions, Map.put(Process.get(:sessions), n, access))
    :ok
  end

  defp seen(answer) do
    live =
      for {n, access} <- Process.get(:sessions), match?({:ok, _}, Auth.session(access)), do: n

    {answer, length(Auth.pairing_links()), Enum.sort(live)}
  end

  defp close do
    limits = %{"clients" => ["desktop"]}
    Policy.write(Process.get(:home), Policy.document(%{}, %{"limits" => limits}))
    :ok = ManagedPolicy.load()
  end

  defp open do
    Policy.remove()
    :ok = ManagedPolicy.load()
  end
end
