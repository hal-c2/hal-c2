defmodule HalC2.CodexLaunchArgsPropTest do
  @moduledoc """
  `HalC2.Codex.LaunchArgs` over generated launch arguments and profiles (#3919): whatever
  is asked of the three arguments `codex app-server` refuses, every other one comes
  through as it was and in order, the user's own overrides win over the profile, and the
  local provider wins over both. `HalC2.Codex.Toml` reads back what it writes.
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

  # --- generators ---------------------------------------------------------------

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
