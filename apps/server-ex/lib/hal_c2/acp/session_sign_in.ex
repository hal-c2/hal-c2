defmodule HalC2.Acp.SessionSignIn do
  @moduledoc """
  A registry agent that refuses a thread's session for want of a sign-in, signing in by
  itself (upstream's `authenticateAfterRequired`).

  Nobody is there to finish a sign-in while a thread starts, so only a method the agent
  runs on its own will do, and a page or a form it asks for meanwhile is declined: the
  user signs in from the provider's settings instead, where they are shown one.
  """

  import HalC2.Acp.Elicitation, only: [is_request: 1]

  alias HalC2.JsonRpc.Connection

  require Logger

  @doc "The sign-in method `instance` is set to use, or nil."
  @spec configured(String.t()) :: String.t() | nil
  def configured(instance) do
    with id when is_binary(id) <-
           get_in(HalC2.Settings.settings(), [
             "providerInstances",
             instance,
             "config",
             "authMethodId"
           ]),
         id when id != "" <- String.trim(id) do
      id
    else
      _ -> nil
    end
  end

  @doc """
  The method to sign in with, of the `methods` the agent listed (nil when it listed
  none at all): the `configured` one, else the first the agent runs itself. `:none` when
  it has no such method.
  """
  @spec choose(term, String.t() | nil) :: {:ok, String.t()} | :none | {:refused, String.t()}
  def choose(nil, nil), do: :none
  def choose(nil, configured), do: {:ok, configured}

  def choose(methods, configured) do
    methods = for %{"id" => id} = method when is_binary(id) <- List.wrap(methods), do: method

    if configured,
      do: methods |> Enum.find(&(&1["id"] == configured)) |> usable(configured),
      else: Enum.find_value(methods, :none, &(agent_runs?(&1) && {:ok, &1["id"]}))
  end

  defp usable(nil, configured) do
    {:refused, ~s(ACP agent did not advertise configured authentication method "#{configured}")}
  end

  defp usable(method, configured) do
    if agent_runs?(method),
      do: {:ok, configured},
      else:
        {:refused,
         ~s(ACP authentication method "#{configured}" requires #{method["type"]} authentication, ) <>
           "which cannot run inside a headless provider session"}
  end

  defp agent_runs?(method), do: method["type"] in [nil, "agent"]

  @doc """
  Has the agent of `instance`, which refused a session with `refusal`, sign in by itself.
  `:ok` once it has. `{:refused, message}` tells the user why it could not, and the agent
  may still be at it: the caller stops it. `{:error, reason}` is `refusal` when there is
  no way to try, and how the agent ended when it did.

  Called by the connection's handler. Bounded by `:acp_session_sign_in_timeout`; what else
  the agent sends meanwhile stays in the handler's mailbox.
  """
  @spec run(pid, String.t(), term, map) :: :ok | {:refused, String.t()} | {:error, term}
  def run(conn, instance, methods, refusal) do
    with "acpRegistry" <- HalC2.Acp.driver(instance),
         {:ok, method} <- choose(methods, configured(instance)) do
      tag = make_ref()
      timeout = Application.get_env(:hal_c2, :acp_session_sign_in_timeout, 60_000)
      Connection.ask(conn, "authenticate", %{"methodId" => method}, tag)

      conn
      |> await(tag, System.monotonic_time(:millisecond) + timeout)
      |> told(instance, timeout)
    else
      {:refused, message} -> {:refused, message}
      _ -> {:error, refusal}
    end
  end

  defp await(conn, tag, deadline) do
    receive do
      {:json_rpc, ^conn, {:reply, ^tag, reply}} ->
        reply

      {:json_rpc, ^conn, {:request, id, method, _params}} when is_request(method) ->
        Connection.respond(conn, id, {:ok, %{"action" => "decline"}})
        await(conn, tag, deadline)

      # Left for the handler too, which ends what else ran on the connection.
      {:EXIT, ^conn, reason} = exit ->
        send(self(), exit)

        case reason do
          {:shutdown, {_kind, %{} = ended}} -> {:error, ended}
          _ -> {:error, :closed}
        end
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end

  defp told({:ok, _}, _instance, _timeout), do: :ok
  defp told({:error, :closed}, _instance, _timeout), do: {:error, :closed}
  defp told({:error, %{"ended" => true} = ended}, _instance, _timeout), do: {:error, ended}

  defp told({:error, :timeout}, instance, timeout),
    do: refused(instance, "It did not answer in #{div(timeout, 1000)} seconds")

  defp told({:error, reason}, instance, _timeout), do: refused(instance, reason)

  defp refused(instance, reason) do
    fixed = "#{HalC2.Acp.label(instance)} is not signed in, and could not sign in by itself."
    message = HalC2.Acp.Auth.explained(instance, fixed, reason)
    Logger.warning("ACP session sign-in failed: #{message}")

    {:refused,
     message <> " Sign in to it in the provider's settings, then send the message again."}
  end
end
