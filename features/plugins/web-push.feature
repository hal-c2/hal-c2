# Sources:
#   apps/server-ex/lib/hal_c2/push.ex (registrations, deciding which alerts are due)
#   apps/server-ex/lib/hal_c2/push/alerts.ex (what an alert says, the activity card)
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.NotificationChannel)
#   apps/server-ex/lib/hal_c2/flows/nodes/triggers.ex (trigger.alert)
#   plugins/web-push/plugin.json (the push:deliver permission, the shipped flow, the notify node)
#   plugins/web-push/mc/web_push_plugin.ex (delivery to each registered phone)
#   plugins/web-push/mc/crypto.ex (RFC 8291 encryption and delivery to a UnifiedPush endpoint)
#   features/mobile/notifications.feature (what the phone does with an alert)
#   docs/user/web-push.md
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/web-push.feature
# (steps in test/steps/plugins/web_push_steps.exs, on the real package in
# plugins/web-push copied into the MC's plugins directory). The phone's side —
# registering, showing and tapping alerts — stays in
# features/mobile/notifications.feature; this file covers delivery leaving the core:
# the core decides that a thread needs the user and says so as an alert event, and
# this plugin carries it to the phones. In-app and OS notifications on the clients
# are core and are not covered here.

@plugin-web-push
Feature: Web push delivery
  The MC itself no longer sends anything to a phone. It keeps the phones'
  registrations and decides which alerts are due, then hands each due alert to the
  notification channels that are on and to flows that start on an alert. The web
  push plugin is the channel that carries an alert to every registered phone,
  encrypted for that phone, through the UnifiedPush distributor its owner picked —
  no HAL-C2-hosted service in between. The plugin also ships a notify node, so a
  flow can carry an alert to the phones itself. With the plugin off or absent the
  MC works as before; alerts simply go nowhere outside it.

  Background:
    Given an MC running the web-push plugin
    And a phone registered for push

  @mc
  Scenario: A finished turn is pushed to the phone by the plugin
    When an agent in "Fix checkout" finishes its turn
    Then the phone is pushed an alert for "Fix checkout"
    And no HAL-C2-hosted service carries the alert

  @mc
  Scenario: A registration made before the plugin was enabled keeps working
    Given the phone registered for push before the web-push plugin was enabled
    When an agent in "Fix checkout" finishes its turn
    Then the phone is pushed an alert for "Fix checkout"

  @mc
  Scenario: With the plugin off, registrations still work and nothing is pushed
    Given the web-push plugin is off
    When the phone registers for push again
    Then the registration is accepted
    When an agent in "Fix checkout" finishes its turn
    Then the phone is pushed nothing

  @mc
  Scenario: The plugin's shipped flow carries the alert through its notify node, once
    Given the web-push plugin's alerts flow is on
    When an agent in "Fix checkout" finishes its turn
    Then the phone is pushed one alert for "Fix checkout"

  @mc
  Scenario: A flow of the user's starts when an alert is due
    Given a flow that is on and starts on an alert
    When an agent in "Fix checkout" finishes its turn
    Then that flow has run with the alert for "Fix checkout"

  @mc
  Scenario: An endpoint that is gone loses its registration
    Given the phone's endpoint answers that it is gone
    When an agent in "Fix checkout" finishes its turn
    Then the phone is no longer registered for push
