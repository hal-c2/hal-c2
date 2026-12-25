defmodule HalC2.CodexTomlTest do
  use ExUnit.Case, async: true

  alias HalC2.Codex.Toml

  test "reads what a Codex configuration is written with" do
    text = """
    \uFEFF# Codex
    model = "gpt-5.4" # the default
    'quoted key' = 'C:\\raw'
    escaped = "a\\tb \\"c\\" \\u00e9"
    numbers = [1_000, -2, 0xff, 1.5, 1e3,
      # a comment in a list
    ]
    since = 1979-05-27 07:32:00Z
    notes = \"""
    one \\
        two
    three\"""
    lines = '''
    it''s'''
    tui.theme = "dark"

    [model_providers.acme]
    name = "Acme"
    query = { "api.version" = "1", nested = { on = true } }

    [[hooks.stop]]
    command = "a"
    [hooks.stop.env]
    X = "1"
    [[hooks.stop]]
    command = "b"
    """

    assert Toml.decode(text) ==
             {:ok,
              %{
                "model" => "gpt-5.4",
                "quoted key" => "C:\\raw",
                "escaped" => "a\tb \"c\" é",
                "numbers" => [1000, -2, 255, 1.5, 1.0e3],
                "since" => {:raw, "1979-05-27 07:32:00Z"},
                "notes" => "one two\nthree",
                "lines" => "it''s",
                "tui" => %{"theme" => "dark"},
                "model_providers" => %{
                  "acme" => %{
                    "name" => "Acme",
                    "query" => %{"api.version" => "1", "nested" => %{"on" => true}}
                  }
                },
                "hooks" => %{
                  "stop" => [
                    %{"command" => "a", "env" => %{"X" => "1"}},
                    %{"command" => "b"}
                  ]
                }
              }}

    assert Toml.decode("a = 1\r\nb = 2\r\n") == {:ok, %{"a" => 1, "b" => 2}}
  end

  test "names the line it cannot read" do
    for {text, line} <- [
          {"a = 1\nb = \n", 2},
          {"a = 1\n\na = 2\n", 3},
          {"a = \"open\nb = 1", 1},
          {"[table\n", 1},
          {"a = 1 b = 2", 1},
          {"a = 1\n[a.b]\n", 2},
          {"x = 1\ny = [1, 2", 2},
          {"a = nope", 1},
          {"a = 1e999", 1},
          {<<"a = 1\n", 0xFF>>, 1}
        ],
        do: assert(Toml.decode(text) == {:error, {:line, line}}, inspect(text))
  end

  test "a value is read whole or not at all" do
    assert Toml.value(~s( "a" )) == {:ok, "a"}
    assert Toml.value("[1, {a = 'b'}]") == {:ok, [1, %{"a" => "b"}]}
    for text <- ["acme", "", "1 2", ~s("a), "tru"], do: assert(Toml.value(text) == :error)
  end

  test "a value is written on one line" do
    value = %{"b" => ["x\ny", 1, 2.5, false], "a.c" => {:raw, "inf"}, "d" => "\x7F"}
    assert Toml.encode(value) == ~S({"a.c"=inf, b=["x\ny", 1, 2.5, false], d="\u007F"})
    assert Toml.value(Toml.encode(value)) == {:ok, value}
    assert Toml.to_json(value) == %{"b" => ["x\ny", 1, 2.5, false], "a.c" => "inf", "d" => "\x7F"}
  end
end
