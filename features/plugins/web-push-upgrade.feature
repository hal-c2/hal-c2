# Sources:
#   apps/server-ex/lib/hal_c2/plugins/bundled.ex (bundled plugin packages)
#   apps/server-ex/lib/hal_c2/plugins/migration.ex (the upgrade migration, its store-meta evidence)
#   apps/server-ex/lib/hal_c2/push.ex (registrations, kept in the store's meta as `push:` rows)
#   plugins/web-push/plugin.json (defaultEnabled, the migration it declares)
#   features/plugins/bundled-packages.feature (bundled packages in general)
#   docs/user/web-push.md
#
# Run from apps/server-ex with
#   mise exec -- mix features plugins/web-push-upgrade.feature
# (steps in test/steps/plugins/web_push_steps.exs). This file has its own
# background because the upgrade it describes starts from an MC the plugin has
# never run on; the plugin's everyday behaviour is in web-push.feature.

@plugin-web-push
Feature: Upgrading to the web-push plugin
  Push used to be the MC's own: a phone registered, and the core encrypted and
  sent its alerts. After the upgrade the delivery is the bundled web-push
  plugin's. Nobody loses the feature for that: a phone already registered is
  the sign the feature was in use — its registration sits in the store, since
  push kept no settings — so on the first start that ships the plugin it is on
  and granted exactly what the core already did with those registrations, and
  the phone's alerts keep coming without the user approving anything.

  Background:
    Given a phone registered for push with an MC that still sent push itself

  @mc
  Scenario: A phone registered before the upgrade is alerted without being asked again
    When the MC is updated and starts again
    And an agent in "Fix checkout" finishes its turn
    Then the phone is pushed an alert for "Fix checkout"
    And the user was never asked to approve the web-push plugin
