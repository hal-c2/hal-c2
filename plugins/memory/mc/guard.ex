defmodule HalC2Plugins.Memory.Guard do
  @moduledoc """
  What the memory plugin checks before it stores anything, as plain functions:

    * `redact/1` blanks what looks like a secret (tokens, keys, passwords) in text an
      agent or the user gives, so memory never holds one;
    * `external?/1` says whether a tool an agent called brings outside content into its
      conversation (a web page, a search, the browser, another MCP server), which is
      what makes a thread's writes wait for review;
    * `project_key/2` names a project's memory by its git remote, so every clone and
      worktree of one repository shares it, and by the MC's project id only when the
      project has no remote it can be known by.
  """

  @redacted "[redacted]"

  # Each pattern matches a whole secret; `key=value` forms keep the key so the
  # observation still reads.
  @secrets [
    # PEM private keys, whole block.
    ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|\z)/s,
    # GitHub, GitLab, Slack, OpenAI and Anthropic, Google, AWS, Stripe, npm tokens.
    ~r/\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})/,
    ~r/\bglpat-[A-Za-z0-9_-]{20,}/,
    ~r/\bxox[abposr]-[A-Za-z0-9-]{10,}|\bxapp-[A-Za-z0-9-]{10,}/,
    ~r/\bsk-(ant-)?[A-Za-z0-9_-]{20,}/,
    ~r/\bAIza[0-9A-Za-z_-]{35}/,
    ~r/\b(AKIA|ASIA)[0-9A-Z]{16}\b/,
    ~r/\b[rs]k_live_[0-9A-Za-z]{16,}/,
    ~r/\bnpm_[A-Za-z0-9]{30,}/,
    # A JSON web token.
    ~r/\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/,
    # Credentials in a URL: scheme://user:secret@host.
    ~r{(?<=://)[^/\s:@]+:[^/\s@]+(?=@)}
  ]

  # `Authorization: Bearer x`, `password = x`, `"api_key": "x"`: the value goes, a
  # quoted one whole, whatever it holds (escaped quotes too), keeping its quotes. A
  # quote closes the value only where the value can end and with no other key's
  # assignment inside; one that does not takes the rest of the line with it, so in
  # `password="a token="b"` nothing of the token stays. A quoted value may sit on the
  # line after its key (YAML) when that line closes it, through its last quote if the
  # first cannot end it; an unquoted one when it is that whole line and not a key of
  # its own, so prose under a `password:` label and an unclosed note stay.
  @keys "password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|client[_-]?secret"
  @key "\\b(?:#{@keys})[\"']?[^\\S\\r\\n]*[:=]"
  @assigned ~r/(?i)(\bbearer[^\S\r\n]+|#{@key}[^\S\r\n]*)((?:\r?\n\s*)?"(?:(?!#{@key})(?:[^"\\\r\n]|\\[^\r\n]))+"(?=[\s,;})\]&.\/>]|\z)|(?:\r?\n\s*)?'(?:(?!#{@key})(?:[^'\\\r\n]|\\[^\r\n]))+'(?=[\s,;})\]&.\/>]|\z)|"[^"\r\n][^\r\n]*|'[^'\r\n][^\r\n]*|\r?\n\s*"[^"\r\n][^\r\n]*"|\r?\n\s*'[^'\r\n][^\r\n]*'|[^\s"',;]{6,}|\r?\n[^\S\r\n]*[^\s"',;]{5,}[^\s"',;:](?=[^\S\r\n]*(?:\r?\n|\z)))/
  @already [@redacted, ~s("#{@redacted}"), "'#{@redacted}'"]

  @doc """
  `text` with each secret it holds replaced by `[redacted]`, and how many were.
  """
  def redact(text) when is_binary(text) do
    {text, count} =
      Enum.reduce(@secrets, {text, 0}, fn pattern, {text, count} ->
        {Regex.replace(pattern, text, @redacted), count + length(Regex.scan(pattern, text))}
      end)

    assigned =
      @assigned
      |> Regex.scan(text)
      |> Enum.count(fn [_, _, value] -> elem(lead(value), 1) not in @already end)

    text =
      Regex.replace(@assigned, text, fn whole, key, value ->
        case lead(value) do
          {_, value} when value in @already -> whole
          {lead, "\"" <> _} -> key <> lead <> ~s("#{@redacted}")
          {lead, "'" <> _} -> key <> lead <> "'#{@redacted}'"
          {lead, _value} -> key <> lead <> @redacted
        end
      end)

    {text, count + assigned}
  end

  # A value split from the line break and indent before it, which stay.
  defp lead(value) do
    rest = String.trim_leading(value)
    {binary_part(value, 0, byte_size(value) - byte_size(rest)), rest}
  end

  # The tools that fetch or search the web, by the names providers give them
  # (Claude's `WebFetch`, Codex's and HAL-C2's `web_search`, OpenCode's `webfetch`),
  # compared without case, `_` or `-`.
  @web ~w(webfetch websearch fetch webrequest browse browser)
  # HAL-C2's own MCP server, whose tools are safe but for its browser.
  @own ~w(hal-c2 hal_c2)
  # HAL-C2's tools that read pages or devices from outside.
  @own_external ~w(preview_ device_)

  @doc """
  Whether a tool call named `tool` (as plugins hear it: Claude's `mcp__<server>__<tool>`,
  Codex's `<server>.<tool>`, or a provider's own name) brings outside content into the
  conversation that made it. A name it does not know is no outside content: the
  plugin can only judge tools by name.
  """
  def external?(tool) when is_binary(tool) do
    case server_tool(tool) do
      {server, name} when server in @own ->
        Enum.any?(@own_external, &String.starts_with?(name, &1))

      {_server, _name} ->
        true

      nil ->
        bare(tool) in @web or String.starts_with?(bare(tool), "websearch") or
          String.starts_with?(bare(tool), "webfetch")
    end
  end

  def external?(_tool), do: false

  defp server_tool("mcp__" <> rest) do
    case String.split(rest, "__", parts: 2) do
      [server, name] when server != "" and name != "" -> {server, name}
      _ -> nil
    end
  end

  defp server_tool(tool) do
    case String.split(tool, ".", parts: 2) do
      [server, name] when server != "" and name != "" -> {server, name}
      _ -> nil
    end
  end

  defp bare(tool), do: tool |> String.downcase() |> String.replace(["_", "-", " "], "")

  @doc """
  The key of a project's memory: `git:<host>/<owner>/<name>` from its remote as the MC
  reads it (`%{"host", "repository"}`, as `HalC2.Plugins.Host.projects/1` gives it),
  lower-cased so every clone spelling the remote differently agrees, or
  `project:<id>` when it has none.
  """
  def project_key(%{"host" => host, "repository" => repository}, _project_id)
      when is_binary(host) and host != "" and is_binary(repository) and repository != "",
      do: String.downcase("git:#{host}/#{repository}")

  def project_key(_remote, project_id), do: "project:#{project_id}"
end
