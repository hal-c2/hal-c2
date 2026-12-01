defmodule HalC2.Test.FakeAws do
  @moduledoc """
  A fake `aws` CLI for `HalC2.Aws` (its `:aws_cli` app env), so nothing reaches AWS.

  `cli(test)` tells `test` every call, `{:aws, env, args}`, and answers: who the
  credentials are (`111111111111`, or `222222222222` for the role's `ASIAROLE` key), a
  role's credentials, Cost Explorer in two pages, and `AccessDenied` for budgets. A
  profile named in `expired:` answers as an SSO session that ran out.

  `sso_login(test)` stands in for `aws sso login` (`:aws_sso_login`): it shows the device
  code, tells `test` `{:aws_signing_in, profile, pid}` and signs in once `pid` is sent
  `:confirmed`.
  """

  @account "111111111111"
  @role_account "222222222222"
  @code "ABCD-EFGH"

  def account, do: @account
  def code, do: @code
  def url, do: "https://device.sso.us-east-1.amazonaws.com/?user_code=#{@code}"

  def cli(test, opts \\ []) do
    expired = Keyword.get(opts, :expired, [])
    pause? = Keyword.get(opts, :pause, false)

    fn env, args ->
      send(test, {:aws, env, args})
      env = Map.new(env)

      # With `pause: true` the first page of Cost Explorer waits for `:go`, telling the
      # test `{:aws_paused, pid}`, so it can change things while a call is under way.
      if pause? and match?(["ce" | _], args) and "--next-page-token" not in args do
        send(test, {:aws_paused, self()})

        receive do
          :go -> :ok
        end
      end

      case args do
        ["sts", "get-caller-identity" | _] ->
          cond do
            env["AWS_PROFILE"] in expired ->
              {:error,
               "Error when retrieving token from sso: Token has expired and refresh failed"}

            env["AWS_ACCESS_KEY_ID"] == "ASIAROLE" ->
              {:ok, identity(@role_account)}

            true ->
              {:ok, identity(@account)}
          end

        ["sts", "assume-role" | _] ->
          {:ok,
           %{
             "Credentials" => %{
               "AccessKeyId" => "ASIAROLE",
               "SecretAccessKey" => "role-secret",
               "SessionToken" => "role-token"
             }
           }}

        ["ce", "get-cost-and-usage" | rest] ->
          if "--next-page-token" in rest,
            do: {:ok, %{"ResultsByTime" => [%{"page" => 2}]}},
            else: {:ok, %{"ResultsByTime" => [%{"page" => 1}], "NextPageToken" => "two"}}

        ["budgets", "describe-budgets" | _] ->
          {:error,
           "An error occurred (AccessDeniedException): not authorized to perform budgets:ViewBudget"}

        _ ->
          {:ok, %{}}
      end
    end
  end

  def sso_login(test) do
    fn profile, told ->
      send(test, {:aws_signing_in, profile, self()})
      told.(url(), @code)
      receive do: (:confirmed -> :ok)
    end
  end

  @doc "An AWS config with the SSO profile `name`, as `aws configure sso` writes it."
  def sso_profile(name) do
    """
    [profile #{name}]
    sso_start_url = https://example.awsapps.com/start
    sso_region = us-east-1
    sso_account_id = #{@account}
    sso_role_name = Billing
    """
  end

  defp identity(account),
    do: %{"Account" => account, "Arn" => "arn:aws:iam::#{account}:user/reader"}
end
