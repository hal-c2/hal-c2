defmodule HalC2.Steps.Flows.Capabilities do
  @moduledoc """
  What a flow's nodes may do (`features/flows/capabilities.feature`): the MC's AWS
  connections over `integrations.aws.*` and the `aws` shape, against the fake `aws` of
  `HalC2.Test.FakeAws`, so nothing reaches AWS. The `"aws"` client watches the shape.

  The billing flows are a `test.requests` source (`HalC2.Test.FlowNodes`) feeding an
  `aws.billing` node; a run is run by hand with the requests it asks. A plugin's billing
  flow is written by `HalC2.Steps.Flows.PluginFlows`.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.{Flows, StreamState, Streams}
  alias HalC2.Flows.Shipped
  alias HalC2.Steps.Flows.PluginFlows
  alias HalC2.Test.{FakeAws, Mc}
  alias HalC2.Test.Mc.World

  @key "AKIAIOSFODNN7EXAMPLE"
  @secret "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
  @usage %{
    "timePeriod" => %{"start" => "2026-11-01", "end" => "2026-12-01"},
    "granularity" => "DAILY",
    "metrics" => ["UnblendedCost"]
  }
  @ended ~w(completed failed cancelled)

  # --- the connections ------------------------------------------------------------------

  step "the user adds the AWS connection {string} with an access key",
       %{args: [name]} = context do
    add_keys(context, name)
  end

  step "the AWS connection {string} with an access key", %{args: [name]} = context do
    add_keys(context, name)
  end

  step "the AWS config has the SSO profile {string}", %{args: [profile]} = context do
    context = ready(context)
    File.write!(config_file(context), FakeAws.sso_profile(profile))
    context
  end

  step "the user adds the AWS connection {string} with the profile {string}",
       %{args: [name, profile]} = context do
    save(context, %{"name" => name, "type" => "profile", "profile" => profile})
  end

  step "the AWS connection {string} with the profile {string} whose SSO session has expired",
       %{args: [name, profile]} = context do
    context = ready(context)
    World.put_app_env(:aws_cli, FakeAws.cli(self(), expired: [profile]))
    save(context, %{"name" => name, "type" => "profile", "profile" => profile})
  end

  step "the AWS connection {string} with the MC's own credentials", %{args: [name]} = context do
    save(context, %{"name" => name, "type" => "default"})
  end

  step "the user adds the AWS connection {string} taking on a role with {string}",
       %{args: [name, source]} = context do
    save(context, %{
      "name" => name,
      "type" => "assumeRole",
      "roleArn" => "arn:aws:iam::222222222222:role/billing",
      "source" => id(context, source)
    })
  end

  step "the user checks the AWS connection {string}", %{args: [name]} = context do
    {reply, context} =
      World.call(context, "integrations.aws.verify", %{"id" => id(context, name)})

    Map.put(context, :reply, reply)
  end

  step "the AWS connection {string} shows the account {string} and its ARN",
       %{args: [name, account]} = context do
    {connection, context} = await(context, &(&1 && &1["accountId"] == account), name)
    assert connection["arn"] == "arn:aws:iam::#{account}:user/reader"
    assert connection["verifiedAt"]
    context
  end

  step "its access key shows as set but is never shown again", context do
    {status, context} = World.call!(context, "integrations.aws.status")
    assert Enum.all?(status["connections"], &(&1["type"] != "keys" or &1["keysSet"]))
    {settings, context} = World.call!(context, "server.getSettings")
    kept = File.read!(Path.join([HalC2.Paths.data_dir(), "aws", "connections.json"]))

    for payload <- [status, settings, context.reply, kept], word <- [@key, @secret] do
      refute inspect(payload) =~ word
    end

    context
  end

  # --- signing in -----------------------------------------------------------------------

  step "the user signs in to the AWS connection {string}", %{args: [name]} = context do
    {reply, context} =
      World.call!(context, "integrations.aws.signIn", %{"id" => id(context, name)})

    assert %{"status" => "starting"} = reply
    assert_receive {:aws_signing_in, _profile, login}, 10_000
    Map.put(context, :aws_login, login)
  end

  step "the page shows the device code and where to confirm it", context do
    {frame, client} =
      Mc.await(watch(context) |> World.client("aws"), fn frame ->
        frame["t"] == "aws" and frame["status"]["signIn"]["status"] == "waiting"
      end)

    assert %{"code" => code, "url" => url} = frame["status"]["signIn"]
    assert code == FakeAws.code()
    assert url == FakeAws.url()
    World.put_client(context, "aws", client)
  end

  step "the user confirms the code", context do
    send(context.aws_login, :confirmed)
    context
  end

  step "the AWS connection {string} says to sign in again", %{args: [name]} = context do
    assert {:error, message, _} = context.reply
    assert message =~ "Sign in again"
    {connection, context} = await(context, &(&1 && &1["error"]), name)
    assert connection["error"] =~ "Sign in again"
    context
  end

  # --- removing and forgetting ----------------------------------------------------------

  step "the AWS connection {string} cannot be removed while {string} uses it",
       %{args: [source, user]} = context do
    {reply, context} =
      World.call(context, "integrations.aws.remove", %{"id" => id(context, source)})

    assert {:error, message, _} = reply
    assert message =~ user
    {status, context} = World.call!(context, "integrations.aws.status")
    assert Enum.any?(status["connections"], &(&1["name"] == source))
    context
  end

  step "the user forgets the access key of {string}", %{args: [name]} = context do
    {_, context} =
      World.call!(context, "integrations.aws.forgetKeys", %{"id" => id(context, name)})

    context
  end

  step "the access key of {string} shows as not set", %{args: [name]} = context do
    {status, context} = World.call!(context, "integrations.aws.status")
    assert %{"keysSet" => false} = named(status, name)
    context
  end

  step "the secret store no longer holds it", context do
    for {_, id} <- context.aws_ids do
      refute File.exists?(Path.join([HalC2.Paths.data_dir(), "secrets", "aws-keys-#{id}.bin"]))
    end

    context
  end

  step "the AWS connection {string} is listed with its access key set",
       %{args: [name]} = context do
    {status, context} = World.call!(context, "integrations.aws.status")
    assert %{"type" => "keys", "keysSet" => true} = named(status, name)
    context
  end

  # --- the aws.billing node -------------------------------------------------------------

  step "a flow whose aws.billing node may read billing data with {string}",
       %{args: [name]} = context do
    context |> billing_flow("AWS costs", [name]) |> grant_node()
  end

  step "the flow runs with two Cost Explorer requests for {string}",
       %{args: [name]} = context do
    run_billing(context, [usage("first", context, name), usage("second", context, name)])
  end

  step "the flow runs with a request for {string} with {string}",
       %{args: [op, name]} = context do
    run_billing(context, [%{usage("only", context, name) | "op" => op}])
  end

  step "the flow runs with a Cost Explorer request whose granularity is {string}",
       %{args: [granularity]} = context do
    request = usage("only", context, "Prod keys")
    run_billing(context, [put_in(request, ["params", "granularity"], granularity)])
  end

  step "the flow runs with a Cost Explorer request that comes back in two pages", context do
    run_billing(context, [usage("only", context, "Prod keys")])
  end

  step "both requests are answered", context do
    answers = output(context, "answers")
    assert %{"first" => %{"ok" => _}, "second" => %{"ok" => _}} = answers
    context
  end

  step "the node's output says {string} is the account {string}",
       %{args: [name, account]} = context do
    assert %{"accountId" => ^account} = output(context, "identities")[id(context, name)]
    context
  end

  step "{string} signed in once", %{args: [name]} = context do
    id = id(context, name)

    signed_in =
      for {env, ["sts", "get-caller-identity" | _]} <- context.aws_calls,
          env = Map.new(env),
          env["AWS_ACCESS_KEY_ID"] == @key,
          do: id

    assert signed_in == [id]
    context
  end

  step "that request is refused as not one of the operations it may run", context do
    assert %{"only" => %{"error" => why}} = output(context, "answers")
    assert why =~ "is not one of"
    context
  end

  step "that request is refused", context do
    assert %{"only" => %{"error" => _}} = output(context, "answers")
    context
  end

  step "nothing reached AWS", context do
    assert context.aws_calls == []
    context
  end

  step "the run shows the node made {int} {string} requests", %{args: [n, op]} = context do
    assert %{^op => ^n} = billing_run_node(context)["counts"]
    context
  end

  # --- a paid node's floor --------------------------------------------------------------

  step "the flow ran on its own at {word} with a Cost Explorer request",
       %{args: [at]} = context do
    context = context |> turn_on() |> on_its_own(at)
    assert billing_run_node(context)["status"] == "completed"
    context
  end

  step "the flow runs on its own at {word} with a Cost Explorer request",
       %{args: [at]} = context do
    on_its_own(context, at)
  end

  step "the run fails saying the node may not bill before {string}", %{args: [at]} = context do
    node = billing_run_node(context)
    assert node["status"] == "failed"
    assert node["error"] =~ "not before #{at}"
    context
  end

  step "no Cost Explorer request reached AWS", context do
    assert for({_, ["ce" | _]} = call <- context.aws_calls, do: call) == []
    context
  end

  step "the flow running on its own at {word} is answered", %{args: [at]} = context do
    context = on_its_own(context, at)
    assert billing_run_node(context)["status"] == "completed"
    context
  end

  step "the flow run by hand at {word} is answered", %{args: [at]} = context do
    clock(at)
    context = run_billing(context, [usage("only", context, "Prod keys")])
    assert billing_run_node(context)["status"] == "completed"
    context
  end

  step "a flow whose agent tool feeds an aws.billing node that may read billing data with {string}",
       %{args: [name]} = context do
    context = context |> create_flow("AWS costs") |> add_billing([name], nil)
    tool = %{"name" => "aws_costs", "arguments" => ["requests"]}
    {trigger, context} = add_node(context, "trigger.mcpTool", tool, -300)
    {step, context} = add_node(context, "test.toolRequests", %{}, -150)

    {_, context} =
      World.call!(context, "flow.edge.connect", %{
        "flowId" => context.flow,
        "from" => %{"nodeId" => trigger, "port" => "arguments"},
        "to" => %{"nodeId" => step, "port" => "arguments"}
      })

    {_, context} =
      World.call!(context, "flow.edge.connect", %{
        "flowId" => context.flow,
        "from" => %{"nodeId" => step, "port" => "requests"},
        "to" => %{"nodeId" => context.billing, "port" => "requests"}
      })

    context |> grant_node() |> turn_on()
  end

  # Each request comes back in two pages: two calls of `n / 4` requests make `n`.
  step "an agent's tool calls at {word} make {int} Cost Explorer requests",
       %{args: [at, n]} = context do
    replies = for _ <- 1..2, do: context |> tool_call(at, div(n, 4)) |> elem(0)
    Map.put(context, :replies, replies)
  end

  step "each of those calls is answered", context do
    assert Enum.all?(context.replies, &match?({:ok, _}, &1))
    context
  end

  step "the agent calls the tool again at {word}", %{args: [at]} = context do
    {reply, calls} = tool_call(context, at, 1)
    Map.merge(context, %{replies: [reply], aws_calls: calls})
  end

  step "the call fails saying the next request may go at {string}", %{args: [at]} = context do
    assert [{:error, "flow_failed", why}] = context.replies
    assert why =~ "the next may go at #{at}"
    context
  end

  step "the agent's call at {word} is answered", %{args: [at]} = context do
    assert {{:ok, _}, _} = tool_call(context, at, 1)
    context
  end

  # --- grants ---------------------------------------------------------------------------

  # "the flow {string}" is `HalC2.Steps.Flows`'s.

  step "the user adds an aws.billing node reading with {string}", %{args: [name]} = context do
    add_billing(context, [name], nil)
  end

  step "the flow {string} is held awaiting a grant", %{args: [name]} = context do
    assert %{"code" => "awaitingGrant", "missing" => [_ | _]} = held(context, name)
    context
  end

  step "the grant asked for says {string}", %{args: [consent]} = context do
    assert [%{"consent" => ^consent}] = Flows.get(context.flow)["held"]["missing"]
    context
  end

  step "the grant asked for limits it to {string}", %{args: [limit]} = context do
    assert [%{"limit" => ^limit}] = Flows.get(context.flow)["held"]["missing"]
    context
  end

  step "the flow {string} does not run", %{args: [name]} = context do
    {reply, context} = World.call(context, "flow.runNow", %{"flowId" => flow(context, name)})
    assert {:error, _, %{"_tag" => "FlowHeld"}} = reply
    context
  end

  step "the flow {string} held for its aws.billing node reading with {string}",
       %{args: [flow, name]} = context do
    context = billing_flow(context, flow, [name])
    assert %{"code" => "awaitingGrant"} = held(context, flow)
    context
  end

  step "the user grants the node", context do
    grant_node(context)
  end

  step "the flow {string} is no longer held", %{args: [name]} = context do
    assert held(context, name) == nil
    context
  end

  step "the flow {string} can run", %{args: [name]} = context do
    assert flow(context, name) == context.flow
    context = run_billing(context, [])
    assert billing_run_node(context)["status"] == "completed"
    context
  end

  step "the flow {string} whose aws.billing node was granted reading with {string}",
       %{args: [flow, name]} = context do
    context |> billing_flow(flow, [name], ["ce:GetCostAndUsage"]) |> grant_node()
  end

  step "the flow {string} whose aws.billing node was granted reading with {string} and {string}",
       %{args: [flow, first, second]} = context do
    context |> billing_flow(flow, [first, second], ["ce:GetCostAndUsage"]) |> grant_node()
  end

  step "the plugin {string} shipped the flow {string}, whose aws.billing node was granted reading with {string}",
       %{args: [plugin, flow, name]} = context do
    context = connection(context, name)

    context =
      context
      |> PluginFlows.ship(plugin, "costs", shipped_billing(context, [name]))
      |> PluginFlows.enable(plugin, [])

    id = Shipped.id(plugin, "costs")
    assert %{"code" => "awaitingGrant"} = Flows.get(id)["held"]

    context
    |> put_in([:flows, flow], id)
    |> Map.merge(%{flow: id, plugin: plugin, shipped: [name]})
    |> grant_node()
  end

  step "the plugin that shipped the flow adds {string} in an update", %{args: [name]} = context do
    context = connection(context, name)
    shipped = context.shipped ++ [name]

    context
    |> PluginFlows.update_plugin(context.plugin, shipped_billing(context, shipped))
    |> Map.put(:shipped, shipped)
  end

  step "the user adds the connection {string} to the node", %{args: [name]} = context do
    context = connection(context, name)
    update_billing(context, "connections", &(&1 ++ [id(context, name)]))
  end

  step "the user removes the connection {string} from the node", %{args: [name]} = context do
    update_billing(context, "connections", &(&1 -- [id(context, name)]))
  end

  step "the user adds the operation {string} to the node", %{args: [op]} = context do
    update_billing(context, "ops", &(&1 ++ [op]))
  end

  # A run is under way, its first Cost Explorer page asked, when the grant is revoked.
  step "the user revokes the node's grant", context do
    World.put_app_env(:aws_cli, FakeAws.cli(self(), pause: true))
    context = start_run(context, [usage("only", context, "Prod keys")])
    assert_receive {:aws_paused, call}, 10_000

    {_, context} =
      World.call!(context, "flow.revoke", %{
        "flowId" => context.flow,
        "nodeId" => context.billing,
        "permission" => "aws:read"
      })

    flush_aws()
    send(call, :go)
    context
  end

  step "a run already under way fails that node as not granted", context do
    context = await_run(context)
    assert %{"status" => "failed", "error" => why} = billing_run_node(context)
    assert why =~ "not granted"
    context
  end

  # --- helpers --------------------------------------------------------------------------

  # The MC's AWS service with the fake CLI, and an AWS config of the scenario's own.
  defp ready(%{aws_ready: true} = context), do: context

  defp ready(context) do
    World.put_env("AWS_CONFIG_FILE", config_file(context))
    World.put_env("AWS_SHARED_CREDENTIALS_FILE", Path.join(context.mc.home, "aws-credentials"))
    World.put_app_env(:aws_cli, FakeAws.cli(self()))
    World.put_app_env(:aws_sso_login, FakeAws.sso_login(self()))
    Mc.ensure(HalC2.Aws)
    context |> Map.put(:aws_ready, true) |> Map.put(:aws_ids, %{})
  end

  defp config_file(context), do: Path.join(context.mc.home, "aws-config")

  defp save(context, connection) do
    context = ready(context)

    {result, context} =
      World.call!(context, "integrations.aws.save", %{"connection" => connection})

    assert %{"id" => id} = result
    put_in(context, [:aws_ids, connection["name"]], id)
  end

  defp add_keys(context, name) do
    context = save(context, %{"name" => name, "type" => "keys"})

    {reply, context} =
      World.call(context, "integrations.aws.saveKeys", %{
        "id" => id(context, name),
        "accessKeyId" => @key,
        "secretAccessKey" => @secret
      })

    assert {:ok, _} = reply
    Map.put(context, :reply, reply)
  end

  defp id(context, name), do: Map.fetch!(context.aws_ids, name)

  # --- flows ----------------------------------------------------------------------------

  defp flows_ready(%{flows_ready: true} = context), do: context

  defp flows_ready(context) do
    World.put_app_env(:flow_node_types, HalC2.Test.FlowNodes.modules())
    Mc.ensure(HalC2.Flows.Supervisor)
    context |> Map.put(:flows_ready, true) |> Map.put_new(:flows, %{})
  end

  defp create_flow(context, name) do
    context = context |> ready() |> flows_ready()
    {%{"flowId" => id}, context} = World.call!(context, "flow.create", %{"name" => name})
    context |> put_in([:flows, name], id) |> Map.put(:flow, id)
  end

  defp flow(context, name), do: (context[:flows] || %{})[name] || name

  defp held(context, name), do: Flows.get(flow(context, name))["held"]

  # The connection `name` with an access key, added unless the scenario has it.
  defp connection(context, name) do
    context = ready(context)
    if Map.has_key?(context.aws_ids, name), do: context, else: add_keys(context, name)
  end

  # The flow `name`: requests fed to an aws.billing node reading with `connections`, and
  # `ops` when given (all five otherwise).
  defp billing_flow(context, name, connections, ops \\ nil) do
    context |> create_flow(name) |> add_billing(connections, ops)
  end

  defp add_billing(context, connections, ops) do
    context = Enum.reduce(connections, flows_ready(context), &connection(&2, &1))
    {source, context} = add_node(context, "test.requests", %{}, 0)
    config = %{"connections" => Enum.map(connections, &id(context, &1))}
    config = if ops, do: Map.put(config, "ops", ops), else: config
    {billing, context} = add_node(context, "aws.billing", config, 300)

    {_, context} =
      World.call!(context, "flow.edge.connect", %{
        "flowId" => context.flow,
        "from" => %{"nodeId" => source, "port" => "requests"},
        "to" => %{"nodeId" => billing, "port" => "requests"}
      })

    Map.merge(context, %{source: source, billing: billing})
  end

  defp add_node(context, type, config, x) do
    {%{"nodeId" => id}, context} =
      World.call!(context, "flow.node.add", %{
        "flowId" => context.flow,
        "type" => type,
        "position" => %{"x" => x, "y" => 40},
        "config" => config
      })

    {id, context}
  end

  # A plugin's flow file: requests fed to an aws.billing node reading with `connections`.
  defp shipped_billing(context, connections) do
    node = fn id, type, config, x ->
      %{"id" => id, "type" => type, "config" => config, "position" => %{"x" => x, "y" => 0}}
    end

    %{
      "nodes" => [
        node.("source", "test.requests", %{}, 0),
        node.(
          "read",
          "aws.billing",
          %{
            "connections" => Enum.map(connections, &id(context, &1)),
            "ops" => ["ce:GetCostAndUsage"]
          },
          300
        )
      ],
      "edges" => [
        %{
          "from" => %{"nodeId" => "source", "port" => "requests"},
          "to" => %{"nodeId" => "read", "port" => "requests"}
        }
      ]
    }
  end

  defp update_billing(context, key, fun) do
    node =
      StreamState.get(Streams.state(Flows.stream_id(context.flow)), "flowNode")[context.billing]

    value = fun.(node["config"][key])

    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => context.flow,
        "nodeId" => context.billing,
        "config" => %{key => value}
      })

    context
  end

  # Grants what the held flow asks for, as the editor does with the hold's `missing`.
  defp grant_node(context) do
    %{"missing" => missing} = Flows.get(context.flow)["held"]

    Enum.reduce(missing, context, fn need, context ->
      {_, context} =
        World.call!(context, "flow.grant", %{
          "flowId" => context.flow,
          "nodeId" => need["nodeId"],
          "permission" => need["permission"],
          "scope" => need["scope"]
        })

      context
    end)
  end

  defp usage(key, context, name),
    do: %{
      "key" => key,
      "connection" => id(context, name),
      "op" => "ce:GetCostAndUsage",
      "params" => @usage
    }

  # Runs the flow with `requests` and keeps what reached AWS meanwhile (`await_run/1`).
  defp run_billing(context, requests), do: context |> start_run(requests) |> await_run()

  defp start_run(context, requests) do
    flush_aws()

    {%{"runId" => run}, context} =
      World.call!(context, "flow.runNow", %{
        "flowId" => context.flow,
        "nodeId" => context.source,
        "inputs" => %{"requests" => requests}
      })

    Map.put(context, :run, run)
  end

  defp await_run(context) do
    run_id = context.run

    World.await_stream(Flows.stream_id(context.flow), fn state ->
      run = StreamState.get(state, "flowRun")[run_id]
      run && run["status"] in @ended
    end)

    Map.put(context, :aws_calls, aws_calls())
  end

  defp billing_run_node(context) do
    run = StreamState.get(Streams.state(Flows.stream_id(context.flow)), "flowRun")[context.run]
    run["nodes"][context.billing]
  end

  defp output(context, port) do
    {%{"value" => value}, _} =
      World.call!(context, "flow.run.value", %{
        "flowId" => context.flow,
        "runId" => context.run,
        "nodeId" => context.billing,
        "port" => port
      })

    value
  end

  defp flush_aws do
    receive do
      {:aws, _, _} -> flush_aws()
    after
      0 -> :ok
    end
  end

  defp aws_calls do
    receive do
      {:aws, env, args} -> [{env, args} | aws_calls()]
    after
      0 -> []
    end
  end

  # The meter's clock at `hh:mm` UTC on a fixed day.
  defp clock(at) do
    [h, m] = at |> String.split(":") |> Enum.map(&String.to_integer/1)
    ms = DateTime.to_unix(~U[2026-12-01 00:00:00Z], :millisecond) + (h * 60 + m) * 60_000
    World.put_app_env(:flow_meter_clock, fn -> ms end)
  end

  defp turn_on(context) do
    payload = %{"flowId" => context.flow, "enabled" => true}
    {_, context} = World.call!(context, "flow.setEnabled", payload)
    context
  end

  # A run of the flow nobody asked for, as a schedule's is, at `at`.
  defp on_its_own(context, at) do
    clock(at)
    flush_aws()

    {:ok, %{"id" => run}, _} =
      HalC2.Flows.Live.call(context.flow, %{
        node_id: context.source,
        payload: %{"requests" => [usage("only", context, "Prod keys")]},
        key: "schedule:" <> HalC2.Environment.uuid4(),
        summary: "On schedule",
        coalesce: true
      })

    Map.merge(context, %{run: run, aws_calls: aws_calls()})
  end

  # An agent's call of the flow's tool at `at` with `n` Cost Explorer requests, as the
  # hal-c2 MCP server makes it, and what reached AWS meanwhile.
  defp tool_call(context, at, n) do
    clock(at)
    flush_aws()
    requests = for i <- 1..n, do: usage("r#{i}", context, "Prod keys")
    reply = Flows.call_tool("aws_costs", %{"requests" => requests})
    {reply, aws_calls()}
  end

  defp named(status, name), do: Enum.find(status["connections"], &(&1["name"] == name))

  defp watch(%{clients: %{"aws" => _}} = context), do: context

  defp watch(context) do
    shape = %{"type" => "aws", "mc" => Atom.to_string(node())}
    World.put_client(context, "aws", Mc.sub(World.client(context, "aws"), 1, shape))
  end

  # Waits for the watched status to show the connection `name` as `fun` wants it.
  defp await(context, fun, name) do
    context = watch(context)

    {frame, client} =
      Mc.await(World.client(context, "aws"), fn frame ->
        frame["t"] == "aws" and fun.(named(frame["status"], name))
      end)

    {named(frame["status"], name), World.put_client(context, "aws", client)}
  end
end
