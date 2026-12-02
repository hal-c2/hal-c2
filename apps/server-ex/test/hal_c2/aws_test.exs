defmodule HalC2.AwsTest do
  use ExUnit.Case, async: false

  alias HalC2.Aws
  alias HalC2.Aws.Billing

  @moduletag :tmp_dir
  @moduletag :capture_log

  @key "AKIAIOSFODNN7EXAMPLE"
  @secret "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    System.put_env("AWS_CONFIG_FILE", Path.join(dir, "aws-config"))
    System.put_env("AWS_SHARED_CREDENTIALS_FILE", Path.join(dir, "aws-credentials"))

    on_exit(fn ->
      Application.delete_env(:hal_c2, :aws_cli)
      Application.delete_env(:hal_c2, :aws_sso_login)
      System.delete_env("AWS_CONFIG_FILE")
      System.delete_env("AWS_SHARED_CREDENTIALS_FILE")

      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)
    end)

    %{dir: dir}
  end

  defp fake(test), do: HalC2.Test.FakeAws.cli(test)

  @usage %{
    "timePeriod" => %{"start" => "2026-11-01", "end" => "2026-12-01"},
    "granularity" => "DAILY",
    "metrics" => ["UnblendedCost"],
    "groupBy" => [%{"type" => "DIMENSION", "key" => "SERVICE"}],
    "filter" => %{"Dimensions" => %{"Key" => "LINKED_ACCOUNT", "Values" => ["111111111111"]}}
  }

  describe "Billing" do
    test "takes only the five read-only operations" do
      assert Billing.ops() ==
               ~w(ce:GetCostAndUsage ce:GetCostForecast ce:GetAnomalies budgets:ViewBudget sts:GetCallerIdentity)

      for op <-
            ~w(s3:GetObject secretsmanager:GetSecretValue ce:DeleteAnomalyMonitor sts:AssumeRole) do
        assert {:error, _} =
                 Billing.validate(%{
                   "key" => "k",
                   "connection" => "c",
                   "op" => op,
                   "params" => %{}
                 })
      end
    end

    test "builds the CLI arguments from structured params, never from a caller's words" do
      assert {:ok, args} = Billing.args("ce:GetCostAndUsage", @usage)

      assert args == [
               "ce",
               "get-cost-and-usage",
               "--time-period",
               ~s({"End":"2026-12-01","Start":"2026-11-01"}),
               "--granularity",
               "DAILY",
               "--metrics",
               "UnblendedCost",
               "--group-by",
               ~s([{"Key":"SERVICE","Type":"DIMENSION"}]),
               "--filter",
               ~s({"Dimensions":{"Key":"LINKED_ACCOUNT","Values":["111111111111"]}})
             ]

      # Words that would be flags or commands are refused where the CLI would read them.
      assert {:error, _} =
               Billing.args("ce:GetCostAndUsage", %{@usage | "granularity" => "--profile x"})

      assert {:error, _} =
               Billing.args("ce:GetCostAndUsage", %{
                 @usage
                 | "metrics" => ["UnblendedCost", "--debug"]
               })

      assert {:error, _} =
               Billing.args("ce:GetCostAndUsage", %{
                 @usage
                 | "filter" => %{"--endpoint-url" => %{}}
               })

      assert {:error, _} =
               Billing.args("ce:GetCostAndUsage", %{
                 @usage
                 | "timePeriod" => %{"start" => "--x", "end" => "2026-12-01"}
               })

      assert {:error, _} = Billing.args("budgets:ViewBudget", %{"accountId" => "1 --region x"})
      assert {:error, _} = Billing.args("sts:GetCallerIdentity", %{"extra" => "s3 cp"})
    end

    test "answers each request, signs each connection in once and counts what it asked" do
      connections = %{
        "keys" => %{"id" => "keys", "name" => "Keys", "type" => "keys"},
        "role" => %{
          "id" => "role",
          "name" => "Role",
          "type" => "assumeRole",
          "roleArn" => "arn:aws:iam::222222222222:role/billing",
          "source" => "keys"
        }
      }

      keys = %{"keys" => %{"accessKeyId" => @key, "secretAccessKey" => @secret}}

      requests = [
        %{
          "key" => "usage",
          "connection" => "role",
          "op" => "ce:GetCostAndUsage",
          "params" => @usage
        },
        %{
          "key" => "budgets",
          "connection" => "keys",
          "op" => "budgets:ViewBudget",
          "params" => %{"accountId" => "111111111111"}
        },
        %{"key" => "nope", "connection" => "keys", "op" => "s3:GetObject", "params" => %{}},
        %{
          "key" => "denied",
          "connection" => "keys",
          "op" => "ce:GetAnomalies",
          "params" => %{"dateInterval" => %{"start" => "2026-11-01", "end" => "2026-12-01"}}
        }
      ]

      allowed? = fn _connection, op -> op != "ce:GetAnomalies" end
      result = Billing.answer(requests, connections, keys, fake(self()), allowed?)

      assert result["answers"]["usage"] == %{
               "ok" => [
                 %{"ResultsByTime" => [%{"page" => 1}], "NextPageToken" => "two"},
                 %{"ResultsByTime" => [%{"page" => 2}]}
               ]
             }

      assert result["answers"]["budgets"]["error"] =~ "may not read AWS Budgets"
      assert result["answers"]["nope"]["error"] =~ "is not one of"
      assert result["answers"]["denied"]["error"] =~ "grant it first"

      assert result["identities"] == %{
               "keys" => %{
                 "accountId" => "111111111111",
                 "arn" => "arn:aws:iam::111111111111:user/reader"
               },
               "role" => %{
                 "accountId" => "222222222222",
                 "arn" => "arn:aws:iam::222222222222:user/reader"
               }
             }

      assert result["counts"] == %{
               "ce:GetCostAndUsage" => 2,
               "budgets:ViewBudget" => 1,
               "sts:GetCallerIdentity" => 2,
               "sts:AssumeRole" => 1
             }

      # Nothing refused reached AWS.
      refute_received {:aws, _, ["ce", "get-anomalies" | _]}
      refute_received {:aws, _, ["s3" | _]}
    end

    test "a grant revoked while the node reads stops it before the next page" do
      connections = %{"mc" => %{"id" => "mc", "name" => "MC", "type" => "default"}}
      # Granted when checked and for the first page, revoked after.
      asked = :counters.new(1, [])

      allowed? = fn _connection, _op ->
        :counters.add(asked, 1, 1)
        :counters.get(asked, 1) <= 2
      end

      request = %{
        "key" => "usage",
        "connection" => "mc",
        "op" => "ce:GetCostAndUsage",
        "params" => @usage
      }

      result = Billing.answer([request], connections, %{}, fake(self()), allowed?)

      assert result["answers"]["usage"]["error"] =~ "may no longer ce:GetCostAndUsage with mc"
      assert result["counts"]["ce:GetCostAndUsage"] == 1
      assert_received {:aws, _, ["ce", "get-cost-and-usage" | _]}
      refute_received {:aws, _, ["ce", "get-cost-and-usage" | _]}
    end

    test "budgets that name no account are the connection's own" do
      connections = %{"mc" => %{"id" => "mc", "name" => "MC", "type" => "default"}}
      request = %{"key" => "b", "connection" => "mc", "op" => "budgets:ViewBudget"}

      Billing.answer([request], connections, %{}, fake(self()))

      assert_received {:aws, _,
                       ["budgets", "describe-budgets", "--account-id", "111111111111" | _]}
    end

    test "a connection that cannot sign in costs nothing" do
      connections = %{"keys" => %{"id" => "keys", "name" => "Keys", "type" => "keys"}}

      result =
        Billing.answer(
          [
            %{
              "key" => "usage",
              "connection" => "keys",
              "op" => "ce:GetCostAndUsage",
              "params" => @usage
            }
          ],
          connections,
          %{},
          fake(self())
        )

      assert result["answers"]["usage"]["error"] =~ "No access key is kept for Keys"
      assert result["counts"] == %{}
      refute_received {:aws, _, _}
    end
  end

  describe "connections" do
    setup do
      start_supervised!(Aws)
      {:ok, _} = Aws.subscribe(self())
      :ok
    end

    test "keys go to the secret store and never reach a client", %{dir: dir} do
      assert {:ok, %{"id" => "prod-keys"}} =
               Aws.handle("save", %{"connection" => %{"name" => "Prod keys", "type" => "keys"}})

      assert {:ok, status} =
               Aws.handle("saveKeys", %{
                 "id" => "prod-keys",
                 "accessKeyId" => @key,
                 "secretAccessKey" => @secret
               })

      assert [%{"id" => "prod-keys", "keysSet" => true}] = status["connections"]

      path = Path.join([dir, "secrets", "aws-keys-prod-keys.bin"])
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

      for payload <- [
            status,
            Aws.status(),
            File.read!(Path.join([dir, "aws", "connections.json"]))
          ] do
        refute inspect(payload) =~ @secret
        refute inspect(payload) =~ @key
      end

      assert {:ok, status} = Aws.handle("forgetKeys", %{"id" => "prod-keys"})
      assert [%{"keysSet" => false}] = status["connections"]
      refute File.exists?(path)
    end

    test "verify says who a connection signs in as, and keeps it" do
      Application.put_env(:hal_c2, :aws_cli, fake(self()))
      {:ok, _} = Aws.handle("save", %{"connection" => %{"name" => "Mine", "type" => "default"}})

      assert {:ok, %{"accountId" => "111111111111", "arn" => arn}} =
               Aws.handle("verify", %{"id" => "mine"})

      assert_receive {:hal_c2_aws, _,
                      %{"connections" => [%{"accountId" => "111111111111", "arn" => ^arn}]}}
    end

    test "an assumed role needs another connection, and that one stays while it is used" do
      {:ok, _} = Aws.handle("save", %{"connection" => %{"name" => "Base", "type" => "default"}})

      assert {:error, _} =
               Aws.handle("save", %{
                 "connection" => %{
                   "name" => "Role",
                   "type" => "assumeRole",
                   "roleArn" => "arn:aws:iam::222222222222:role/r",
                   "source" => "role"
                 }
               })

      assert {:ok, _} =
               Aws.handle("save", %{
                 "connection" => %{
                   "name" => "Role",
                   "type" => "assumeRole",
                   "roleArn" => "arn:aws:iam::222222222222:role/r",
                   "source" => "base"
                 }
               })

      assert {:error, message} = Aws.handle("remove", %{"id" => "base"})
      assert message =~ "Role takes on its role with base"
      assert {:ok, _} = Aws.handle("remove", %{"id" => "role"})
      assert {:ok, %{"connections" => []}} = Aws.handle("remove", %{"id" => "base"})
    end

    test "connections survive a restart of the MC" do
      {:ok, _} =
        Aws.handle("save", %{
          "connection" => %{"name" => "Base", "type" => "default", "region" => "eu-west-1"}
        })

      stop_supervised!(Aws)
      start_supervised!(Aws)
      assert %{"connections" => [%{"id" => "base", "region" => "eu-west-1"}]} = Aws.status()
    end

    # Found by HalC2.AwsConnectionsPropTest: new or forgotten keys cleared the failed check
    # only until the MC restarted.
    test "new or forgotten keys clear a failed check for good" do
      Application.put_env(:hal_c2, :aws_cli, fake(self()))
      {:ok, _} = Aws.handle("save", %{"connection" => %{"name" => "Keys", "type" => "keys"}})

      for change <- [
            fn ->
              Aws.handle("saveKeys", %{
                "id" => "keys",
                "accessKeyId" => @key,
                "secretAccessKey" => @secret
              })
            end,
            fn -> Aws.handle("forgetKeys", %{"id" => "keys"}) end
          ] do
        {:ok, _} = Aws.handle("forgetKeys", %{"id" => "keys"})
        assert {:error, _} = Aws.handle("verify", %{"id" => "keys"})
        assert %{"connections" => [%{"error" => error}]} = Aws.status()
        assert error

        assert {:ok, %{"connections" => [%{"error" => nil}]}} = change.()
        stop_supervised!(Aws)
        start_supervised!(Aws)
        assert %{"connections" => [%{"error" => nil}]} = Aws.status()
      end
    end

    test "an SSO profile signs in with a device code, shown with the status", %{dir: dir} do
      File.write!(Path.join(dir, "aws-config"), HalC2.Test.FakeAws.sso_profile("prod"))
      Application.put_env(:hal_c2, :aws_sso_login, HalC2.Test.FakeAws.sso_login(self()))
      Application.put_env(:hal_c2, :aws_cli, fake(self()))

      {:ok, _} =
        Aws.handle("save", %{
          "connection" => %{"name" => "Prod", "type" => "profile", "profile" => "prod"}
        })

      assert {:ok, %{"status" => "starting"}} = Aws.handle("signIn", %{"id" => "prod"})
      assert_receive {:aws_signing_in, "prod", login}

      assert_receive {:hal_c2_aws, _,
                      %{
                        "signIn" => %{
                          "status" => "waiting",
                          "code" => "ABCD-EFGH",
                          "url" => "https://" <> _
                        }
                      }}

      send(login, :confirmed)
      assert_receive {:hal_c2_aws, _, %{"signIn" => nil}}
      # Signed in, it says who it is at once.
      assert_receive {:hal_c2_aws, _, %{"connections" => [%{"accountId" => "111111111111"}]}}
    end

    test "forgetting keys is refused for a connection that has none, and keeps who it is" do
      Application.put_env(:hal_c2, :aws_cli, fake(self()))
      {:ok, _} = Aws.handle("save", %{"connection" => %{"name" => "Mine", "type" => "default"}})
      {:ok, _} = Aws.handle("verify", %{"id" => "mine"})

      assert {:error, _} = Aws.handle("forgetKeys", %{"id" => "mine"})
      assert {:error, _} = Aws.handle("forgetKeys", %{"id" => "nobody"})
      assert %{"connections" => [%{"accountId" => "111111111111"}]} = Aws.status()
    end

    test "a profile that is not SSO does not sign in" do
      {:ok, _} =
        Aws.handle("save", %{
          "connection" => %{"name" => "Local", "type" => "profile", "profile" => "local"}
        })

      assert {:error, _} = Aws.handle("signIn", %{"id" => "local"})
    end
  end
end
