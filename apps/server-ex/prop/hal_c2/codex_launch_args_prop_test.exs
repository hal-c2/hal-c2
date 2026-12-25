defmodule HalC2.CodexLaunchArgsPropTest do
  @moduledoc """
  `HalC2.Codex.LaunchArgs` over generated launch arguments and profiles (#3919): whatever
  is asked of the three arguments `codex app-server` refuses, every other one comes
  through as it was and in order, the user's own overrides win over the profile, and the
  local provider wins over both. A secret a profile holds, wherever and under whatever
  name, is in neither the arguments nor the error. `HalC2.Codex.Toml` reads back what it
  writes.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Codex.{LaunchArgs, Toml}

  @keys ~w(model model_provider features mcp_servers a b)
  @names ["a", "b", "x-1", "do.cs", "with space", "é", ""]
  @texts ["", "acme", "a \"b\"", "it's", "x\ny\t", "\\", "\x7F", "é", "#", "--oss", "[1]"]
  # Whole arguments that are none of the three, some of them looking like one.
  @others [
    ["--strict-config"],
    ["--enable", "a"],
    ["--disable=b"],
    ["-c", "--oss"],
    ["-c", "-p"],
    ["--config", "--profile"],
    ["--log-dir", "--local-provider"],
    ["--listen", "stdio://"],
    ["--analytics-default-enabled"],
    ["-c=model=mine"],
    ["-cfeatures.a=true"]
  ]

  # Where Codex's configuration holds a credential, then a name no version of it has yet.
  @credentials [
    ~w(mcp_servers x-1 env KEY),
    ~w(mcp_servers x-1 http_headers Authorization),
    ~w(mcp_servers x-1 bearer_token),
    ~w(mcp_servers x-1 oauth client_secret),
    ~w(mcp_enterprise_managed_auth idp client_secret),
    ~w(features multi_agent_v2 message_board_remote bearer_token),
    ~w(model_providers acme experimental_bearer_token),
    ~w(model_providers acme http_headers X-Team),
    ~w(model_providers acme query_params key),
    ~w(shell_environment_policy set NPM),
    ~w(otel exporter otlp-http headers x-team)
  ]
  @secret_names ~w(secret api_key apiKey api-key token refreshToken access_tokens password
                   private_key credentials client-secret passphrase)
  # Settings that say where a credential is, or only sound like one.
  @harmless [
    ~w(mcp_servers x-1 bearer_token_env_var),
    ~w(mcp_servers x-1 env_http_headers Authorization),
    ~w(mcp_servers x-1 env_vars),
    ~w(model_providers acme env_key),
    ~w(a token_file),
    ~w(b max_token_limit)
  ]
  @marker "hunter2-7f3a"

  property "a value written is read back as it was", numtests: HalC2.Prop.numtests(300) do
    forall value <- value() do
      equals(Toml.value(Toml.encode(value)), {:ok, value})
    end
  end

  property "a table written as a document's lines is read back as it was",
    numtests: HalC2.Prop.numtests(200) do
    forall table <- table(@names) do
      text =
        Enum.map_join(table, "\n", fn {key, value} ->
          "#{Toml.encode(key)} = #{Toml.encode(value)} # note"
        end)

      equals(Toml.decode(text), {:ok, table})
    end
  end

  property "arguments with none of the three are not touched",
    numtests: HalC2.Prop.numtests(200) do
    forall {others, rest} <- {list(other()), rest()} do
      args = Enum.concat(others) ++ rest
      equals(LaunchArgs.app_server(args, fn -> exit(:home_read) end), {:ok, args})
    end
  end

  property "every other argument comes through, and the right setting wins",
    numtests: HalC2.Prop.numtests(300) do
    forall {others, asked, rest, profile} <- {list(other()), asked(), rest(), table(@keys)} do
      home =
        Path.join(System.tmp_dir!(), "codex-args-#{System.unique_integer([:positive])}")

      File.mkdir_p!(home)
      File.write!(Path.join(home, "work.config.toml"), document(profile))
      kept = Enum.concat(others)
      args = mixed(others, asked) ++ rest

      result = LaunchArgs.app_server(args, fn -> {:ok, home} end)
      File.rm_rf!(home)

      with {:ok, translated} <- result do
        # What the user set themself, and the parts of what came back.
        own = LaunchArgs.overrides(kept)
        {options, last} = Enum.split(translated, length(translated) - length(rest))
        {same, added} = Enum.split(options, length(kept))
        reached = LaunchArgs.overrides(translated)

        local =
          case asked[:provider] do
            nil -> %{}
            {_spelled, name} -> %{"model_provider" => name}
          end

        under = if asked[:profile], do: profile, else: %{}

        conjunction(
          kept: equals(same, kept),
          rest: equals(last, rest),
          overrides: Enum.all?(Enum.chunk_every(added, 2), &match?(["-c", _], &1)),
          settings:
            equals(
              Map.drop(reached, ~w(model show_raw_agent_reasoning)),
              under |> merge(own) |> Map.merge(local) |> Map.drop(~w(model))
            )
        )
      else
        _ -> false
      end
      |> aggregate(Keyword.keys(asked))
      |> when_fail(IO.inspect({args, profile, result}, label: "launch arguments"))
    end
  end

  property "a secret of a profile is named by its setting, and never said",
    numtests: HalC2.Prop.numtests(300) do
    forall {path, value, listed?, profile} <- {secret_path(), secret(), boolean(), table(@keys)} do
      profile = merge(profile, nest(path, if(listed?, do: ["", value], else: value)))
      result = translated(profile)
      setting = path |> Enum.reject(&(&1 == :list)) |> Enum.join(".")

      with {:error, why} <- result,
           [_, named] <- Regex.run(~r/ sets (\S+), which /, why) do
        String.starts_with?(setting, named) and not (why =~ @marker)
      else
        _ -> false
      end
      |> when_fail(IO.inspect({profile, result}, label: "a secret at #{setting}"))
    end
  end

  property "a profile that only says where a secret is, is followed",
    numtests: HalC2.Prop.numtests(100) do
    forall {path, listed?, profile} <- {elements(@harmless), boolean(), table(@keys)} do
      value = if listed?, do: ["CODEX_KEY"], else: "CODEX_KEY"
      match?({:ok, _}, translated(merge(profile, nest(path, value))))
    end
  end

  # --- generators ---------------------------------------------------------------

  # Tables and lists of tables down to a setting that holds a credential.
  defp secret_path do
    oneof([
      elements(@credentials),
      let {within, name} <- {
            resize(4, list(oneof([:list, elements(~w(a b x-1 later))]))),
            elements(@secret_names)
          } do
        # A document's top is a table.
        Enum.drop_while(within, &(&1 == :list)) ++ [name]
      end
    ])
  end

  defp secret do
    elements([
      @marker,
      "Bearer #{@marker}",
      "https://sam:#{@marker}@example.com/",
      "https://#{@marker}@example.com/"
    ])
  end

  defp nest([], value), do: value
  defp nest([:list | path], value), do: ["first", nest(path, value)]
  defp nest([name | path], value), do: %{name => nest(path, value)}

  defp translated(profile) do
    home = Path.join(System.tmp_dir!(), "codex-args-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "work.config.toml"), document(profile))
    result = LaunchArgs.app_server(["--profile", "work"], fn -> {:ok, home} end)
    File.rm_rf!(home)
    result
  end

  defp other do
    oneof([
      elements(@others),
      let {key, value} <- {elements(~w(model model_provider features.a a.b b)), value()} do
        ["-c", "#{key}=#{Toml.encode(value)}"]
      end
    ])
  end

  defp rest, do: elements([[], ["--", "--oss"], ["--", "-p", "work"]])

  # What is asked of the three, each as the arguments that say it: at least one.
  defp asked do
    let {profile, provider, oss?} <-
          {oneof([
             nil,
             elements([["--profile", "work"], ["--profile=work"], ["-p", "work"], ["-pwork"]])
           ]), oneof([nil, elements(~w(ollama lmstudio other))]), boolean()} do
      profile = if profile || provider, do: profile, else: ["-p=work"]

      if(profile, do: [profile: {profile, "work"}], else: []) ++
        if(provider, do: [provider: {["--local-provider", provider], provider}], else: []) ++
        if(oss? and provider != nil, do: [oss: {["--oss"], nil}], else: [])
    end
  end

  defp value, do: sized(size, value(min(size, 6)))

  defp value(0), do: scalar()

  defp value(size) do
    smaller = value(div(size, 3))

    frequency([
      {4, scalar()},
      {1, resize(3, list(smaller))},
      {2, table(@names, smaller)}
    ])
  end

  defp scalar do
    oneof([
      elements(@texts),
      integer(-5, 5),
      boolean(),
      elements([0.5, -1.0e10, 1.5e-7]),
      {:raw, elements(["1979-05-27", "07:32:00", "inf", "-nan"])}
    ])
  end

  defp table(keys), do: table(keys, value())

  defp table(keys, value) do
    let pairs <- resize(4, list({elements(keys), value})), do: Map.new(pairs)
  end

  # --- the model ----------------------------------------------------------------

  # The asked arguments spread between the others.
  defp mixed(others, asked) do
    asked = for {_name, {args, _value}} <- asked, do: args
    {first, last} = Enum.split(others, div(length(others), 2))
    [head | tail] = asked
    Enum.concat(first ++ [head] ++ last ++ tail)
  end

  defp document(table) do
    Enum.map_join(table, "\n", fn {key, value} -> "#{key} = #{Toml.encode(value)}" end)
  end

  defp merge(%{} = under, %{} = over), do: Map.merge(under, over, fn _, a, b -> merge(a, b) end)
  defp merge(_under, over), do: over
end
