defmodule HalC2.Aws.Cli do
  @moduledoc """
  The `aws` CLI on this MC, signed in as one of the AWS connections of Settings →
  Integrations → AWS (`HalC2.Aws`), so whatever the machine's AWS setup already does
  keeps working:

    * `profile`: a named profile of `~/.aws/config` or `~/.aws/credentials`,
      AWS IAM Identity Center (SSO) profiles and `credential_process` included. An
      SSO profile signs in again with `sso_login/3`.
    * `keys`: an access key kept in the MC's secret store (`HalC2.Secrets`), with a
      session token when it is a temporary one.
    * `assumeRole`: a role taken on with another connection's credentials (`source`),
      with an external ID when the role asks for one, up to five deep.
    * `default`: whatever the MC's own environment gives the CLI.

  Endpoint overrides (`AWS_ENDPOINT_URL` and the like) are taken out, so a machine
  set up for a local emulator still reads its costs from AWS.

  Every request goes through a `run` function, `run.(env, args)` answering
  `{:ok, json}` or `{:error, message}`: `cli/2` here, a fake in the tests. Only
  `HalC2.Aws` and `HalC2.Aws.Billing` call it; the arguments come from
  `HalC2.Aws.Billing.args/2`, never from a caller.
  """

  @types ~w(profile keys assumeRole default)
  @keys ~w(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN)
  @profiles ~w(AWS_PROFILE AWS_DEFAULT_PROFILE)
  @endpoints ~w(AWS_ENDPOINT_URL AWS_ENDPOINT_URL_STS AWS_ENDPOINT_URL_COST_EXPLORER
                AWS_ENDPOINT_URL_BUDGETS AWS_ENDPOINT_URL_SSO AWS_ENDPOINT_URL_SSO_OIDC)
  @common ~w(--output json --no-cli-pager --cli-connect-timeout 15 --cli-read-timeout 60)
  # Cost Explorer and Budgets answer in this region only.
  @billing_region "us-east-1"
  @session "hal-c2"

  def types, do: @types
  def billing_region, do: @billing_region

  @doc """
  The environment the CLI runs with as `connection`, where `connections` are all
  of them by id (an assumed role reaches its source through them) and `keys` the
  access keys kept by connection id. An assumed role is taken on here, with one request.
  """
  def env(connection, connections, keys, run), do: env(connection, connections, keys, run, [])

  defp env(%{"id" => id}, _auths, _keys, _run, seen) when is_binary(id) and length(seen) > 4,
    do: {:error, "#{id} takes on roles more than five deep."}

  defp env(%{"id" => id} = connection, connections, keys, run, seen) do
    region = present(connection["region"]) || @billing_region

    base =
      [{"AWS_PAGER", ""}, {"AWS_REGION", region}, {"AWS_DEFAULT_REGION", region}] ++
        unset(@endpoints)

    cond do
      id in seen ->
        {:error, "#{name(connection)} takes on a role through itself."}

      connection["type"] == "profile" and present(connection["profile"]) == nil ->
        {:error, "#{name(connection)} names no profile."}

      connection["type"] == "profile" ->
        {:ok, base ++ unset(@keys) ++ [{"AWS_PROFILE", String.trim(connection["profile"])}]}

      connection["type"] == "keys" ->
        case keys[id] do
          %{"accessKeyId" => key, "secretAccessKey" => secret} = stored ->
            {:ok,
             base ++
               unset(@profiles ++ @keys) ++
               [{"AWS_ACCESS_KEY_ID", key}, {"AWS_SECRET_ACCESS_KEY", secret}] ++
               case present(stored["sessionToken"]) do
                 nil -> []
                 token -> [{"AWS_SESSION_TOKEN", token}]
               end}

          _ ->
            {:error,
             "No access key is kept for #{name(connection)}; add one in Settings → Integrations → AWS."}
        end

      connection["type"] == "assumeRole" ->
        with {:ok, role} <- required(connection, "roleArn", "a role ARN"),
             {:ok, source} <- source(connection, connections),
             {:ok, source_env} <- env(source, connections, keys, run, [id | seen]),
             {:ok, %{"Credentials" => credentials}} <-
               run.(source_env, assume_args(role, connection)) do
          {:ok,
           base ++
             unset(@profiles ++ @keys) ++
             [
               {"AWS_ACCESS_KEY_ID", credentials["AccessKeyId"]},
               {"AWS_SECRET_ACCESS_KEY", credentials["SecretAccessKey"]},
               {"AWS_SESSION_TOKEN", credentials["SessionToken"]}
             ]}
        else
          {:ok, _answer} ->
            {:error, "AWS did not hand #{name(connection)} credentials for its role."}

          error ->
            error
        end

      connection["type"] == "default" ->
        {:ok, base}

      true ->
        {:error,
         "#{name(connection)} signs in as #{inspect(connection["type"])}, which is not one of #{Enum.join(@types, ", ")}."}
    end
  end

  defp env(_auth, _auths, _keys, _run, _seen), do: {:error, "A connection has no id."}

  defp assume_args(role, connection) do
    ["sts", "assume-role", "--role-arn", role, "--role-session-name", @session] ++
      ["--duration-seconds", "3600"] ++
      case present(connection["externalId"]) do
        nil -> []
        external -> ["--external-id", external]
      end
  end

  defp source(connection, connections) do
    case connections[connection["source"]] do
      nil ->
        {:error,
         "#{name(connection)} takes on its role with credentials it does not name; pick its source."}

      source ->
        {:ok, source}
    end
  end

  defp required(connection, key, what) do
    case present(connection[key]) do
      nil -> {:error, "#{name(connection)} needs #{what}."}
      value -> {:ok, value}
    end
  end

  defp unset(vars), do: Enum.map(vars, &{&1, nil})

  @doc "Who `env` signs in as: `%{\"Account\", \"Arn\", \"UserId\"}`."
  def identity(env, run), do: run.(env, ["sts", "get-caller-identity"])

  @doc "A request to Cost Explorer or Budgets, which answer in #{@billing_region} only."
  def billing(env, args, run), do: run.(env, args ++ ["--region", @billing_region])

  @doc "Every page of a Cost Explorer request, following `NextPageToken`."
  def pages(env, args_for, run, token \\ nil, read \\ []) do
    with {:ok, page} <- billing(env, args_for.(token), run) do
      case page["NextPageToken"] do
        next when is_binary(next) and next != "" and length(read) < 20 ->
          pages(env, args_for, run, next, [page | read])

        _ ->
          {:ok, Enum.reverse([page | read])}
      end
    end
  end

  @doc """
  Runs `aws` with `args` and `env`, and answers its JSON. What it says on stderr
  is the error when it fails, and is kept apart from the JSON when it does not.
  """
  def cli(env, args) do
    case System.find_executable("aws") do
      nil ->
        {:error, "The AWS CLI (aws) is not installed on this MC, or is not on its PATH."}

      aws ->
        errors =
          Path.join(System.tmp_dir!(), "hal-c2-aws-#{System.unique_integer([:positive])}.err")

        try do
          {out, status} =
            System.cmd(
              "sh",
              ["-c", ~s(exec "$0" "$@" 2>"$HAL_C2_AWS_ERRORS"), aws | args ++ @common],
              env: [{"HAL_C2_AWS_ERRORS", errors} | env]
            )

          said = errors |> File.read() |> elem(1) |> to_string() |> String.trim()

          cond do
            status != 0 ->
              {:error,
               if(said == "",
                 do: "aws #{Enum.take(args, 2) |> Enum.join(" ")} failed (#{status}).",
                 else: said
               )}

            String.trim(out) == "" ->
              {:ok, %{}}

            true ->
              case JSON.decode(out) do
                {:ok, json} ->
                  {:ok, json}

                {:error, _} ->
                  {:error,
                   "aws answered something that is not JSON: #{String.slice(out, 0, 200)}"}
              end
          end
        after
          File.rm(errors)
        end
    end
  end

  @doc """
  What the CLI said, as something a person can act on: a sign-in that ran out, no
  credentials, or access Cost Explorer or Budgets needs.
  """
  def explain(message, connection) do
    text = String.downcase(message)
    who = name(connection)

    cond do
      String.contains?(text, "sso") and
          (String.contains?(text, "expired") or String.contains?(text, "refresh failed") or
             (String.contains?(text, "token") and String.contains?(text, "invalid"))) ->
        "The SSO sign-in of #{who} has run out. Sign in again from Settings → Integrations → AWS, or run `aws sso login --profile #{connection["profile"]}` on the MC."

      String.contains?(text, "could not be found") and String.contains?(text, "profile") ->
        "The profile #{connection["profile"]} of #{who} is not in this MC's AWS config."

      String.contains?(text, "unable to locate credentials") ->
        "#{who} found no AWS credentials on this MC."

      String.contains?(text, "invalidclienttokenid") or
          String.contains?(text, "signaturedoesnotmatch") ->
        "AWS does not know the access key of #{who}, or its secret is wrong."

      String.contains?(text, "expiredtoken") ->
        "The credentials of #{who} have expired."

      String.contains?(text, "accessdenied") and String.contains?(text, "assumerole") ->
        "#{who} may not take on its role: #{last_line(message)}"

      String.contains?(text, "accessdenied") and String.contains?(text, "ce:") ->
        "#{who} may not read Cost Explorer; it needs ce:GetCostAndUsage and ce:GetCostForecast (ce:GetAnomalies for anomalies)."

      String.contains?(text, "accessdenied") and String.contains?(text, "budgets:") ->
        "#{who} may not read AWS Budgets; it needs budgets:ViewBudget."

      String.contains?(text, "dataunavailable") ->
        "Cost Explorer has no data for #{who} yet: it takes up to a day after Cost Explorer is turned on."

      String.contains?(text, "user not enabled for cost explorer") ->
        "Cost Explorer is not turned on for the account of #{who}. Turn it on in the Billing console."

      true ->
        "#{who}: #{last_line(message)}"
    end
  end

  defp last_line(message) do
    message
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> Kernel.||(message)
  end

  def name(connection), do: present(connection["name"]) || connection["id"] || "a connection"

  # --- profiles --------------------------------------------------------------------------

  @doc """
  The profiles in this MC's AWS config and credentials files, by name, with what
  the config says of each: its region, and the account and role it signs in to
  (`"sso"` when it signs in through IAM Identity Center). Never a key.
  """
  def profiles(config \\ config_file(), credentials \\ credentials_file()) do
    configured =
      for {section, values} <- ini(config),
          name = profile_name(section),
          name != nil,
          into: %{},
          do: {name, values}

    sessions =
      for {"sso-session " <> session, values} <- ini(config),
          into: %{},
          do: {String.trim(session), values}

    stored = for {name, _values} <- ini(credentials), into: MapSet.new(), do: name

    configured
    |> Map.keys()
    |> MapSet.new()
    |> MapSet.union(stored)
    |> Enum.sort()
    |> Enum.map(fn name ->
      values = configured[name] || %{}
      session = sessions[values["sso_session"]] || %{}
      role = values["role_arn"]

      %{
        "name" => name,
        "region" => values["region"] || values["sso_region"] || session["sso_region"],
        "sso" => Map.has_key?(values, "sso_start_url") or Map.has_key?(values, "sso_session"),
        "accountId" => values["sso_account_id"] || values["aws_account_id"] || account(role),
        "role" => values["sso_role_name"] || role,
        "sourceProfile" => values["source_profile"],
        "keys" => MapSet.member?(stored, name)
      }
    end)
  end

  @doc "The account an ARN is in, or nil."
  def account(arn) when is_binary(arn) do
    case Regex.run(~r/^arn:aws[\w-]*:[\w-]+::(\d{12}):/, arn) do
      [_, account] -> account
      _ -> nil
    end
  end

  def account(_arn), do: nil

  defp profile_name("default"), do: "default"
  defp profile_name("profile " <> name), do: String.trim(name)
  defp profile_name(_section), do: nil

  defp config_file, do: System.get_env("AWS_CONFIG_FILE") || Path.expand("~/.aws/config")

  defp credentials_file,
    do: System.get_env("AWS_SHARED_CREDENTIALS_FILE") || Path.expand("~/.aws/credentials")

  # `[section]` → `%{key => value}`, in file order. Values that continue on indented
  # lines (nested settings such as `s3 =`) are left out.
  defp ini(path) do
    case File.read(path) do
      {:ok, text} ->
        text
        |> String.split(~r/\R/)
        |> Enum.reduce([], fn line, sections ->
          trimmed = String.trim(line)

          cond do
            trimmed == "" or String.starts_with?(trimmed, ["#", ";"]) ->
              sections

            match = Regex.run(~r/^\[(.+)\]$/, trimmed) ->
              [{String.trim(Enum.at(match, 1)), %{}} | sections]

            sections != [] and not String.starts_with?(line, [" ", "\t"]) and
                String.contains?(trimmed, "=") ->
              [{section, values} | rest] = sections
              [key, value] = String.split(trimmed, "=", parts: 2)
              [{section, Map.put(values, String.trim(key), String.trim(value))} | rest]

            true ->
              sections
          end
        end)
        |> Enum.reverse()

      {:error, _} ->
        []
    end
  end

  # --- signing in to SSO -----------------------------------------------------------------

  @doc """
  Signs `profile` in to IAM Identity Center with a device code, the way that works
  for an MC on another machine: `told.(url, code)` hears where to confirm the
  code as soon as the CLI says it, and this answers `:ok` once the sign-in is
  confirmed, or `{:error, message}`. It gives up after `timeout` milliseconds.
  """
  def sso_login(profile, told, timeout \\ 600_000) do
    case System.find_executable("aws") do
      nil ->
        {:error, "The AWS CLI (aws) is not installed on this MC, or is not on its PATH."}

      aws ->
        env =
          for {name, value} <- [{"AWS_PAGER", ""} | unset(@keys ++ @profiles ++ @endpoints)],
              do: {String.to_charlist(name), (value && String.to_charlist(value)) || false}

        port =
          Port.open({:spawn_executable, aws}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            {:line, 4096},
            args: ["sso", "login", "--profile", profile, "--no-browser", "--use-device-code"],
            env: env
          ])

        deadline = System.monotonic_time(:millisecond) + timeout
        listen(port, told, %{url: nil, code: nil, lines: []}, deadline)
    end
  end

  defp listen(port, told, heard, deadline) do
    receive do
      {^port, {:data, {_, line}}} ->
        next = hear(heard, line)

        if next.url && next.code && {next.url, next.code} != {heard.url, heard.code},
          do: told.(next.url, next.code)

        listen(port, told, next, deadline)

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, _}} ->
        {:error,
         "The SSO sign-in failed: " <>
           (heard.lines |> Enum.take(3) |> Enum.reverse() |> Enum.join(" "))}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        with {:os_pid, pid} <- Port.info(port, :os_pid), do: System.cmd("kill", [to_string(pid)])
        Port.close(port)
        {:error, "The SSO sign-in was not confirmed in time."}
    end
  end

  @doc false
  # The confirmation address (one that fills the code in, when the CLI gives one)
  # and the code, from a line the CLI printed.
  def hear(heard, line) do
    line = String.trim(line)
    lines = if line == "", do: heard.lines, else: [line | heard.lines]
    url = Regex.run(~r{https://\S+}, line)
    code = Regex.run(~r/^[A-Z0-9]{4}-[A-Z0-9]{4}$/, line)

    url =
      case url do
        [found] when heard.url == nil -> found
        [found] -> if String.contains?(found, "user_code="), do: found, else: heard.url
        nil -> heard.url
      end

    code =
      case {code, url && Regex.run(~r/user_code=([A-Z0-9]{4}-[A-Z0-9]{4})/, url)} do
        {[found], _} -> found
        {nil, [_, found]} -> heard.code || found
        _ -> heard.code
      end

    %{heard | url: url, code: code, lines: lines}
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
