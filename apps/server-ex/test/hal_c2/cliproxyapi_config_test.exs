Code.require_file("../../../../plugins/cliproxyapi/mc/config.ex", __DIR__)

defmodule HalC2.CliProxyApiConfigTest do
  use ExUnit.Case, async: true

  alias HalC2Plugins.CliProxyApi.Config

  test "user config sections survive while managed fields stay owned by the plugin" do
    preserved = %{
      "routing" => %{"strategy" => "weighted-round-robin", "cooldown" => 30},
      "requests" => %{"max-retries" => 4},
      "observability" => %{
        "logs" => %{"logging-to-file" => false, "user-detail" => true},
        "custom" => "kept"
      },
      "oauth" => %{"auth-dir" => "/elsewhere", "custom" => "kept"},
      "upstream" => %{"timeout" => 60},
      "api-keys" => %{"claude" => [%{"keys" => []}]},
      "server" => %{"host" => "0.0.0.0"},
      "unknown" => "not copied"
    }

    managed = %{
      "server" => %{"host" => "127.0.0.1", "port" => 8317},
      "oauth" => %{"auth-dir" => "/plugin/auths"},
      "observability" => %{"logs" => %{"logging-to-file" => true}}
    }

    assert Config.merge(preserved, managed) == %{
             "server" => %{"host" => "127.0.0.1", "port" => 8317},
             "routing" => %{"strategy" => "weighted-round-robin", "cooldown" => 30},
             "requests" => %{"max-retries" => 4},
             "observability" => %{
               "logs" => %{"logging-to-file" => true, "user-detail" => true},
               "custom" => "kept"
             },
             "oauth" => %{"auth-dir" => "/plugin/auths", "custom" => "kept"},
             "upstream" => %{"timeout" => 60},
             "api-keys" => %{"claude" => [%{"keys" => []}]}
           }
  end
end
