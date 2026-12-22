defmodule HalC2Plugins.CliProxyApi.Models do
  @moduledoc """
  What the proxy serves (`Api.models/2`), as the models of a provider instance, in plain
  functions. The proxy says only each model's id, and an owner that is the account
  serving it rather than the model's maker (Antigravity's and Copilot's accounts serve
  Claude models too), so the id decides whose a model is, its version and its name.

  Claude Code and Codex have a list to add to; another provider gets none.
  """

  @providers ["claude", "codex"]
  # Claude Code's aliases, newest-first order in the picker.
  @aliases ~w(opus fable sonnet haiku)

  # `claude-opus-5-6`, `claude-haiku-4-5-20251001`, `claude-opus-5.5` (Copilot's),
  # `claude-opus-5-5-high` (Antigravity's), and before Claude 4 `claude-3-5-haiku-20241022`.
  @claude ~r/^claude-([a-z]+)-(\d{1,2})(?:[.-](\d{1,2}))?(-\d{8})?(?:-(.+))?$/
  @claude_3 ~r/^claude-(\d)(?:-(\d))?-([a-z]+)(-\d{8})?(?:-(.+))?$/
  # `gpt-5.5`, `gpt-6.3-astra`, `gpt-6-3-astra`.
  @gpt ~r/^gpt-(\d{1,2})(?:[.-](\d{1,2}))?(?:-(.+))?$/

  def providers, do: @providers

  @doc """
  What `HalC2.Plugins.Host.provider_routes/3` `"putModels"` takes for provider `name`:
  the rows its picker lists, newest first within a family, a model older than its
  family's newest marked legacy, and the variables its aliases follow the proxy by.
  """
  def served(name, ids) when name in @providers do
    models =
      for(id <- Enum.uniq(ids), model = parse(name, id), do: model)
      |> Enum.sort_by(&order/1)
      # One model under two spellings, or with and without its date, is listed once.
      |> Enum.uniq_by(& &1.name)

    newest = newest(models)

    %{
      "models" =>
        for model <- models do
          %{
            "slug" => model.id,
            "name" => model.name,
            "isLegacy" =>
              is_map_key(newest, model.family) and model.version < newest[model.family].version
          }
        end,
      "env" => if(name == "claude", do: alias_env(newest), else: %{})
    }
  end

  # The highest version of each family served plain: a variant such as `-high` is the
  # user's to pick, never what an alias or a family's newest stands for.
  defp newest(models) do
    models
    |> Enum.filter(&(&1.family != nil and &1.variant == ""))
    |> Enum.reverse()
    |> Map.new(&{&1.family, &1})
  end

  # Claude Code runs `opus` as the model `ANTHROPIC_DEFAULT_OPUS_MODEL` names, and shows
  # it as `..._NAME` where its own build does not know the model.
  defp alias_env(newest) do
    for family <- @aliases,
        %{} = model <- [newest[family]],
        variable = "ANTHROPIC_DEFAULT_#{String.upcase(family)}_MODEL",
        {name, value} <- [
          {variable, model.id},
          {variable <> "_NAME", String.replace_prefix(model.name, "Claude ", "")}
        ],
        into: %{},
        do: {name, value}
  end

  defp order(model) do
    {major, minor} = model.version
    place = Enum.find_index(@aliases, &(&1 == model.family)) || length(@aliases)
    {place, -major, -minor, model.variant, model.spelling, model.id}
  end

  defp parse("claude", "claude-" <> _ = id) do
    case {Regex.run(@claude, id), Regex.run(@claude_3, id)} do
      {[_, family, major | rest], _} ->
        claude(id, family, major, rest)

      {nil, [_, major, minor, family | rest]} ->
        claude(id, family, major, [minor | rest])

      {nil, nil} ->
        unversioned(id)
    end
  end

  # Codex's own reviewer, and models that draw rather than answer, are not ones to pick.
  defp parse("codex", "gpt-" <> _ = id) do
    case {String.contains?(id, "image"), Regex.run(@gpt, id)} do
      {true, _} -> nil
      {false, [_, major | rest]} -> gpt(id, major, rest)
      {false, nil} -> unversioned(id)
    end
  end

  defp parse("codex", "codex-auto-review"), do: nil
  defp parse("codex", "codex-" <> _ = id), do: unversioned(id)
  defp parse("codex", <<"o", digit, _::binary>> = id) when digit in ?1..?9, do: unversioned(id)
  defp parse(_name, _id), do: nil

  defp claude(id, family, major, rest) do
    {minor, date, variant} = {at(rest, 0), at(rest, 1), at(rest, 2)}
    label = if variant == "", do: "", else: " (#{words(variant, " ")})"

    %{
      id: id,
      family: family,
      version: version(major, minor),
      variant: variant,
      name: "Claude #{String.capitalize(family)} #{dotted(major, minor)}#{label}",
      # Anthropic's own spelling before Copilot's dots, undated before dated, and the
      # latest date first (a date is negative here: "-20241022").
      spelling:
        {String.contains?(id, "."),
         if(date == "", do: -99_999_999, else: String.to_integer(date))}
    }
  end

  # GPT's variants (`sol`, `astra`) are models with versions of their own.
  defp gpt(id, major, rest) do
    {minor, variant} = {at(rest, 0), at(rest, 1)}
    label = if variant == "", do: "", else: "-" <> words(variant, "-")

    %{
      id: id,
      family: "gpt-" <> variant,
      version: version(major, minor),
      variant: "",
      name: "GPT-#{dotted(major, minor)}#{label}",
      # OpenAI's own spelling first.
      spelling: {minor != "" and not String.contains?(id, "."), 0}
    }
  end

  defp unversioned(id),
    do: %{id: id, family: nil, version: {0, 0}, variant: "", name: id, spelling: {false, 0}}

  defp at(groups, index), do: Enum.at(groups, index) || ""

  defp version(major, ""), do: {String.to_integer(major), 0}
  defp version(major, minor), do: {String.to_integer(major), String.to_integer(minor)}

  defp dotted(major, ""), do: major
  defp dotted(major, minor), do: "#{major}.#{minor}"

  defp words(text, joiner),
    do: text |> String.split("-") |> Enum.map_join(joiner, &String.capitalize/1)
end
