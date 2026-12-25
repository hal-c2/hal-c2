defmodule HalC2.Acp.Stderr do
  @moduledoc """
  What an ACP agent wrote to its error output, fit to show in a failure and the MC's log:
  its last 4,096 characters, without escape sequences or control characters, with the
  user's home directory shortened to `~` and pairing links, authorization values, API key
  headers and provider-looking keys replaced. Upstream's `AcpStderr.ts`, with #24015's
  fix: a key's body may hold `_` (`sk-ant-api03-AbC_dEf`), and is redacted whole.
  """

  @max 4_096

  @doc "How much of an agent's error output is kept: 4,096 characters."
  def max, do: @max

  # Each secret is one word after a label of at most two words ("Authorization: Basic"),
  # which `redact_end/1` relies on. `\xEF\xBF\xBD` stands for a byte that was no text
  # (U+FFFD), which ends no key: the rest of it would show.
  @patterns [
    {~r"https?://[^\s]*/pair#[^\s]*"i, "[pairing-url]"},
    {~r"\bBearer\s+(?:[A-Za-z0-9._\-+=/]|\xEF\xBF\xBD)++"i, "Bearer [redacted]"},
    {~r"\bAuthorization:\s*Basic\s+\S+"i, "Authorization: Basic [redacted]"},
    {~r"\bx-api-key:\s*\S+"i, "x-api-key: [redacted]"},
    {~r"\b(?:sk-(?:[A-Za-z0-9]|\xEF\xBF\xBD)(?:[A-Za-z0-9_-]|\xEF\xBF\xBD){7,}+|gh[pousr]_(?:[A-Za-z0-9]|\xEF\xBF\xBD)++|github_pat_(?:\w|\xEF\xBF\xBD)++|glpat-(?:[\w.\-]|\xEF\xBF\xBD)++|xox[a-zA-Z]-(?:[A-Za-z0-9-]|\xEF\xBF\xBD)++)",
     "[redacted]"}
  ]

  # What of a secret a cut can leave at the start of a text: the rest of it, or up to two
  # words of label and then it, with one word more for a cut escape sequence that holds a
  # space. A longer first word is no label.
  @cut_secret ~r/\A\s*(?:\S{1,18}\s+){0,3}\S+/
  # The rest of a cut escape sequence that holds text, a window's title say.
  @cut_sequence ~r/\A[^\a\e\n]*(?:\a|\e\\)/

  # What a terminal would act on and a reader never sees: escape sequences (CSI, then OSC,
  # DCS and their like with their text, then the short ones), control characters but for
  # the newline and the tab, and the marks that reorder text. Gone before the secrets are
  # looked for, as a colour inside a key would hide it. The text of a sequence that never
  # ends stays, as it may be the start of a key.
  @controls [
    {~r/\r\n?/, "\n"},
    {~r/(?:\e\[|\x{9b})[0-?]*[ -\/]*[@-~]/u, ""},
    {~r/\e[\]PX^_][^\a\e\n]*(?:\a|\e\\)/u, ""},
    {~r/\e[ -\/]*[0-~]/u, ""},
    {~r/[^\P{Cc}\n\t]|[\x{200e}\x{200f}\x{202a}-\x{202e}\x{2066}-\x{2069}]/u, ""}
  ]

  @doc "The shown form of `text`, its last `max` characters; `\"\"` when nothing is left."
  @spec sanitize(String.t() | nil, non_neg_integer) :: String.t()
  def sanitize(text, max \\ @max)
  def sanitize(nil, _max), do: ""

  def sanitize(text, max), do: text |> redact() |> last(max) |> String.trim()

  @doc """
  `failure`, then the last lines an agent that died printed, when `reason` is how its
  connection ended (`HalC2.JsonRpc.Connection`'s `"stderr"`): shown as `sanitize/2`
  shows them, as many as fit beside `failure` in `max/0` characters. A failure that
  says why the agent died; `failure` alone for any other reason.
  """
  @spec last_words(String.t(), term) :: String.t()
  def last_words(failure, %{"stderr" => said}) when is_binary(said) and said != "" do
    room = Kernel.max(@max - String.length(failure) - 1, 0)
    String.trim("#{failure}\n#{sanitize(said, room)}")
  end

  def last_words(failure, _reason), do: failure

  @doc """
  `text` without control characters, with the home directory shortened and secrets
  replaced, none of it cut.
  Redaction can lengthen the text, so a caller keeping its start cuts after this.
  """
  @spec redact(String.t() | nil) :: String.t()
  def redact(nil), do: ""

  def redact(text) do
    text = text |> String.replace_invalid() |> replace(@controls)
    homes() |> Enum.reduce(text, &String.replace(&2, &1, "~")) |> replace(@patterns)
  end

  @doc """
  `redact/1` for the end of a longer text, which a cut can have started inside a secret
  that nothing recognizes any more: the first words go, as far as such a secret can
  reach. `"[redacted]"` when they were all there was.
  """
  @spec redact_end(String.t()) :: String.t()
  def redact_end(text) do
    kept = @cut_sequence |> Regex.replace(text, "") |> redact()
    kept = Regex.replace(@cut_secret, kept, "")
    if kept =~ ~r/\S/ or not (text =~ ~r/\S/), do: kept, else: "[redacted]"
  end

  defp replace(text, patterns) do
    Enum.reduce(patterns, text, fn {pattern, with}, text -> Regex.replace(pattern, text, with) end)
  end

  defp last(text, count) do
    length = String.length(text)
    if length > count, do: String.slice(text, length - count, count), else: text
  end

  # Longest first, so a home inside another is shortened whole.
  defp homes do
    [System.get_env("HOME"), System.get_env("USERPROFILE"), System.user_home()]
    |> Enum.filter(&(is_binary(&1) and String.length(&1) > 1))
    |> Enum.map(&String.trim_trailing(&1, "/"))
    |> Enum.uniq()
    |> Enum.sort_by(&(-String.length(&1)))
  end
end
