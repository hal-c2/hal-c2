defmodule HalC2.Steps.Flows.Capabilities do
  @moduledoc """
  What a flow's nodes may do (`features/flows/capabilities.feature`): the MC's AWS
  connections over `integrations.aws.*` and the `aws` shape, against the fake `aws` of
  `HalC2.Test.FakeAws`, so nothing reaches AWS. The `"aws"` client watches the shape.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.{FakeAws, Mc}
  alias HalC2.Test.Mc.World

  @key "AKIAIOSFODNN7EXAMPLE"
  @secret "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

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
