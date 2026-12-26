defmodule HalC2.Mcp.SchemaTest do
  use ExUnit.Case, async: true

  alias HalC2.Mcp.Schema

  @limit %{
    "type" => "object",
    "properties" => %{
      "limit" => %{
        "anyOf" => [
          %{"type" => "integer", "minimum" => 1, "maximum" => 100},
          %{"type" => "null"}
        ]
      }
    },
    "additionalProperties" => true
  }

  test "accepts values inside the bounds, an omitted field and null" do
    assert Schema.validate(@limit, %{}) == :ok
    assert Schema.validate(@limit, %{"limit" => 20}) == :ok
    assert Schema.validate(@limit, %{"limit" => nil}) == :ok
  end

  test "refuses numbers outside the bounds" do
    assert {:error, message} = Schema.validate(@limit, %{"limit" => 0})
    assert message =~ "limit"
    assert {:error, _} = Schema.validate(@limit, %{"limit" => 101})
    # A value of a kind no branch names is the handler's to ignore or answer.
    assert Schema.validate(@limit, %{"limit" => "20"}) == :ok
    assert Schema.validate(@limit, %{"limit" => 2.5}) == :ok
  end

  test "checks arrays and string bounds, but not presence or vocabularies" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "mode" => %{"type" => "string", "enum" => ["a", "b"]},
        "tags" => %{"type" => "array", "maxItems" => 2, "items" => %{"type" => "string"}},
        "text" => %{"type" => "string", "maxLength" => 3}
      },
      "required" => ["mode"],
      "additionalProperties" => false
    }

    assert Schema.validate(schema, %{"mode" => "a", "tags" => ["x"]}) == :ok
    # Omitted fields are the handler's business: several tools default them.
    assert Schema.validate(schema, %{}) == :ok
    # A value outside an enum is the handler's to answer, in its own words.
    assert Schema.validate(schema, %{"mode" => "c"}) == :ok
    assert {:error, _} = Schema.validate(schema, %{"mode" => "a", "tags" => ["x", "y", "z"]})
    assert {:error, _} = Schema.validate(schema, %{"mode" => "a", "text" => "toolong"})
  end

  test "a tool that takes only its own arguments refuses another, naming both" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "threadId" => %{"type" => "string"},
        "nested" => %{"type" => "object", "additionalProperties" => false}
      },
      "additionalProperties" => false
    }

    assert Schema.validate(schema, %{"threadId" => "t"}) == :ok

    assert {:error, message} = Schema.validate(schema, %{"threadId" => "t", "cursor" => 1})
    assert message =~ "arguments.cursor is not an argument"
    assert message =~ "nested, threadId"

    # Only the top level is held to it.
    assert Schema.validate(schema, %{"nested" => %{"extra" => 1}}) == :ok
    # A tool that leaves it open ignores what it does not read.
    assert Schema.validate(Map.put(schema, "additionalProperties", true), %{"x" => 1}) == :ok

    assert {:error, "arguments.x is not an argument of this tool; it takes no arguments."} =
             Schema.validate(%{"type" => "object", "additionalProperties" => false}, %{"x" => 1})
  end

  test "a refusal says which argument was most likely meant" do
    schema = %{"properties" => %{"workspace" => %{}, "threadId" => %{}, "message" => %{}}}
    refused = &Schema.validate(Map.put(schema, "additionalProperties", false), %{&1 => 1})

    for {given, meant} <- [
          {"worktree", "workspace"},
          {"thread_id", "threadId"},
          {"prompt", "message"}
        ] do
      assert {:error, message} = refused.(given)
      assert message =~ ~s(Did you mean "#{meant}"?)
    end

    assert {:error, message} = refused.("colour")
    refute message =~ "Did you mean"
  end

  test "a call takes only the arguments its tool names, however open its schema is" do
    tool = fn name ->
      %{
        "name" => name,
        "inputSchema" => %{
          "properties" => %{"tabId" => %{}},
          "additionalProperties" => true
        }
      }
    end

    arguments = %{"tabId" => "t", "_meta" => %{}}
    assert Schema.validate_call(tool.("queue"), arguments) == :ok
    assert {:error, _} = Schema.validate_call(tool.("queue"), %{"timeoutMs" => 1})
    assert {:error, _} = Schema.validate_call(tool.("preview_status"), %{"cursor" => 1})
    # Left to the preview tool, which says which tools take one.
    assert Schema.validate_call(tool.("preview_status"), %{"timeoutMs" => 1}) == :ok
  end

  test "a discriminator property picks the object branch whose bounds apply" do
    schema = %{
      "anyOf" => [
        %{
          "type" => "object",
          "properties" => %{
            "type" => %{"type" => "string", "enum" => ["interval"]},
            "everyMs" => %{"type" => "integer", "minimum" => 60_000}
          },
          "additionalProperties" => true
        },
        %{
          "type" => "object",
          "properties" => %{
            "type" => %{"type" => "string", "enum" => ["fixed_time"]},
            "weekdays" => %{
              "type" => "array",
              "items" => %{"type" => "integer", "minimum" => 0, "maximum" => 6}
            }
          },
          "additionalProperties" => true
        }
      ]
    }

    assert Schema.validate(schema, %{"type" => "interval", "everyMs" => 60_000}) == :ok
    assert {:error, _} = Schema.validate(schema, %{"type" => "interval", "everyMs" => 1_000})
    assert Schema.validate(schema, %{"type" => "fixed_time", "weekdays" => [1]}) == :ok
    assert {:error, _} = Schema.validate(schema, %{"type" => "fixed_time", "weekdays" => [9]})
  end

  test "the advertised schedule_task schema refuses a sub-minute interval" do
    %{"inputSchema" => schema} =
      Enum.find(HalC2.Mcp.Tools.list(), &(&1["name"] == "schedule_task"))

    good = %{"prompt" => "x", "schedule" => %{"type" => "interval", "everyMs" => 3_600_000}}
    bad = %{"prompt" => "x", "schedule" => %{"type" => "interval", "everyMs" => 1_000}}

    assert Schema.validate(schema, good) == :ok
    assert {:error, _} = Schema.validate(schema, bad)
  end

  # The tool replaces a webhook whenever a schedule is named (`replaceWebhook`), so an
  # agent must be told before it sends one.
  test "the advertised update_scheduled_task says a schedule deletes a webhook" do
    %{"description" => description, "inputSchema" => schema} =
      Enum.find(HalC2.Mcp.Tools.list(), &(&1["name"] == "update_scheduled_task"))

    assert description =~ "deletes its webhook URL and signing secret"
    assert schema["properties"]["schedule"]["description"] =~ "replaces the webhook"
  end

  test "every advertised tool schema accepts its empty-arguments shape when nothing is required" do
    for %{"name" => name, "inputSchema" => schema} <- HalC2.Mcp.Tools.list(),
        (schema["required"] || []) == [] do
      assert Schema.validate(schema, %{}) == :ok, "#{name} should accept %{}"
    end
  end

  test "only enumerations of strings are advertised, at any depth" do
    version = %{"type" => "number", "enum" => [1, 2], "description" => "The version."}
    mode = %{"type" => "string", "enum" => ["a", "b"]}

    tool = fn version ->
      %{
        "name" => "publish",
        "inputSchema" => %{
          "type" => "object",
          # An argument that is itself called "enum" is not an enumeration.
          "properties" => %{"version" => version, "mode" => mode, "enum" => mode},
          "anyOf" => [%{"properties" => %{"versions" => %{"items" => version}}}],
          "required" => ["version"]
        }
      }
    end

    assert Schema.advertised(tool.(version)) == tool.(Map.delete(version, "enum"))
    assert Schema.advertised(tool.(mode)) == tool.(mode)
    assert Schema.advertised(%{"enum" => ["a", nil]}) == %{}
  end
end
