# Sources:
#   /run/media/…/claude-node-editor/spec.md, phase 3 (the flows campaign's agreed design)
#   hal-c2/aws-budget-plugin 762afb6 mc/aws.ex and mc/costs.ex (the AWS calls the MC took over)
#   hal-c2/aws-budget-plugin 6dc3b56 (hal-c2/aws-budget-plugin#2: its flow over aws.billing and these grants)
#   apps/server-ex/lib/hal_c2/aws.ex (the MC's AWS connections; keys in the secret store)
#   apps/server-ex/lib/hal_c2/aws/cli.ex (signing in: profiles, SSO device codes, keys, roles)
#   apps/server-ex/lib/hal_c2/aws/billing.ex (the five read-only billing operations)
#   hal-c2/aws-budget-plugin mc/aws_budget.ex (polls no closer than 30 minutes apart; hal-c2/hal-c2#1928)
#   apps/server-ex/lib/hal_c2/flows/meter.ex (a paid node's floor: its interval and budget)
#   apps/server-ex/lib/hal_c2/slack.ex (the integration AWS connections sit beside)
#   packages/contracts/src/aws.ts (integrations.aws.*, the aws shape)
#   packages/contracts/src/flow.ts (flow.grant, flow.revoke, the awaitingGrant hold, run counts)

Feature: What a flow's nodes may do
  Some nodes reach outside the MC with the environment's own sign-ins. The first is AWS:
  Settings → Integrations → AWS keeps how the environment signs in to AWS, and the
  aws.billing node reads billing data with those connections. A node that needs more than
  it was allowed holds its flow until the user grants it, by name, and taking the grant
  back stops that node. Credentials stay with the connection: no edge ever carries them.

  Background:
    Given a connected environment

  Rule: The environment keeps its AWS connections beside Slack
    # One environment's connections belong to its MC. A connection signs in with a profile
    # (an SSO profile by device code), access keys kept in the secret store, a role taken
    # on with another connection, or the MC's own credentials.

    @mc @desktop @mobile @tui @backlog-mobile @backlog-tui
    Scenario: The user adds a connection with access keys and checks who it is
      Given the user has opened the Integrations settings
      When the user adds the AWS connection "Prod keys" with an access key
      And the user checks the AWS connection "Prod keys"
      Then the AWS connection "Prod keys" shows the account "111111111111" and its ARN
      And its access key shows as set but is never shown again

    @mc @desktop @mobile @tui @backlog-mobile @backlog-tui
    Scenario: An SSO profile signs in with a device code
      Given the user has opened the Integrations settings
      And the AWS config has the SSO profile "prod"
      When the user adds the AWS connection "Prod" with the profile "prod"
      And the user signs in to the AWS connection "Prod"
      Then the page shows the device code and where to confirm it
      When the user confirms the code
      Then the AWS connection "Prod" shows the account "111111111111" and its ARN

    @mc @desktop @mobile @tui @backlog-mobile @backlog-tui
    Scenario: A role is taken on with another connection, which stays while it is used
      Given the user has opened the Integrations settings
      And the AWS connection "Base" with the MC's own credentials
      When the user adds the AWS connection "Billing role" taking on a role with "Base"
      Then the AWS connection "Base" cannot be removed while "Billing role" uses it

    @mc
    Scenario: A connection that cannot sign in says why
      Given the AWS connection "Prod" with the profile "prod" whose SSO session has expired
      When the user checks the AWS connection "Prod"
      Then the AWS connection "Prod" says to sign in again

    @mc @desktop @mobile @tui @backlog-mobile @backlog-tui
    Scenario: The user forgets a connection's access key
      Given the user has opened the Integrations settings
      And the AWS connection "Prod keys" with an access key
      When the user forgets the access key of "Prod keys"
      Then the access key of "Prod keys" shows as not set
      And the secret store no longer holds it

    @mc
    Scenario: Connections survive a restart of the MC
      Given the AWS connection "Prod keys" with an access key
      When the MC restarts
      Then the AWS connection "Prod keys" is listed with its access key set

  @mc
  Rule: The aws.billing node reads billing data and nothing else

    Scenario: Each request is answered, and each connection signs in once a run
      Given a flow whose aws.billing node may read billing data with "Prod keys"
      When the flow runs with two Cost Explorer requests for "Prod keys"
      Then both requests are answered
      And the node's output says "Prod keys" is the account "111111111111"
      And "Prod keys" signed in once

    Scenario Outline: Only the five read-only operations reach AWS
      Given a flow whose aws.billing node may read billing data with "Prod keys"
      When the flow runs with a request for "<operation>" with "Prod keys"
      Then that request is refused as not one of the operations it may run
      And nothing reached AWS

      Examples:
        | operation                      |
        | s3:GetObject                   |
        | secretsmanager:GetSecretValue  |
        | ce:DeleteAnomalyMonitor        |
        | sts:AssumeRole                 |

    Scenario: A request's words never become the AWS CLI's flags
      Given a flow whose aws.billing node may read billing data with "Prod keys"
      When the flow runs with a Cost Explorer request whose granularity is "--profile other"
      Then that request is refused
      And nothing reached AWS

    Scenario: The run counts what the node asked AWS
      Given a flow whose aws.billing node may read billing data with "Prod keys"
      When the flow runs with a Cost Explorer request that comes back in two pages
      Then the run shows the node made 2 "ce:GetCostAndUsage" requests

    Scenario: A paid node refuses a request sooner than its minimum interval
      Given a flow whose aws.billing node may read billing data with "Prod keys"
      And the flow ran on its own at 09:00 with a Cost Explorer request
      When the flow runs on its own at 09:10 with a Cost Explorer request
      Then the run fails saying the node may not bill before "09:30 UTC"
      And no Cost Explorer request reached AWS
      And the flow running on its own at 09:30 is answered
      And the flow run by hand at 09:40 is answered

    Scenario: An agent's tool calls to a paid node stop at its budget
      Given a flow whose agent tool feeds an aws.billing node that may read billing data with "Prod keys"
      When an agent's tool calls at 09:00 make 60 Cost Explorer requests
      Then each of those calls is answered
      When the agent calls the tool again at 09:20
      Then the call fails saying the next request may go at "10:00 UTC"
      And no Cost Explorer request reached AWS
      And the agent's call at 10:00 is answered

  @mc
  Rule: A node that needs more than it was granted holds its flow until the user grants it

    Scenario: A new aws.billing node holds its flow with consent that names it
      Given the flow "AWS costs"
      When the user adds an aws.billing node reading with "Prod keys"
      Then the flow "AWS costs" is held awaiting a grant
      And the grant asked for says "AWS Cost Explorer may read billing data with Prod keys"
      And the grant asked for limits it to "At most 60 Cost Explorer requests an hour, and on its own at most once every 30 minutes."
      And the flow "AWS costs" does not run

    Scenario: Granting the node lets the flow run
      Given the flow "AWS costs" held for its aws.billing node reading with "Prod keys"
      When the user grants the node
      Then the flow "AWS costs" is no longer held
      And the flow "AWS costs" can run

    Scenario Outline: A change that needs more holds the flow again
      Given the flow "AWS costs" whose aws.billing node was granted reading with "Prod keys"
      When <the node is changed>
      Then the flow "AWS costs" is held awaiting a grant

      Examples:
        | the node is changed                                            |
        | the user adds the connection "Staging keys" to the node        |
        | the user adds the operation "ce:GetAnomalies" to the node      |

    Scenario: An update of the plugin that shipped the flow that needs more holds it again
      Given the plugin "costs" shipped the flow "AWS costs", whose aws.billing node was granted reading with "Prod keys"
      When the plugin that shipped the flow adds "Staging keys" in an update
      Then the flow "AWS costs" is held awaiting a grant

    Scenario: A change that needs less keeps the grant
      Given the flow "AWS costs" whose aws.billing node was granted reading with "Prod keys" and "Staging keys"
      When the user removes the connection "Staging keys" from the node
      Then the flow "AWS costs" is not held

    Scenario: Revoking a grant stops that node
      Given the flow "AWS costs" whose aws.billing node was granted reading with "Prod keys"
      When the user revokes the node's grant
      Then the flow "AWS costs" is held awaiting a grant
      And a run already under way fails that node as not granted
      And nothing reached AWS

  @desktop @mobile @tui @backlog-mobile @backlog-tui
  Rule: The editor shows what a held flow waits for

    Scenario: The user accepts a node's grant from the flow editor
      Given the flow "AWS costs" held for its aws.billing node reading with "Prod keys"
      When the user opens the flow "AWS costs"
      Then the aws.billing node says "AWS Cost Explorer may read billing data with Prod keys"
      When the user grants it
      Then the flow "AWS costs" is no longer held

    # The MC sends it as the need's `limit`; the clients are hal-c2/hal-c2#2298.
    @backlog-desktop
    Scenario: The editor shows a paid node's limit beside its consent
      Given the flow "AWS costs" held for its aws.billing node reading with "Prod keys"
      When the user opens the flow "AWS costs"
      Then the aws.billing node says "At most 60 Cost Explorer requests an hour, and on its own at most once every 30 minutes."
