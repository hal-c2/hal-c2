# Sources:
#   apps/server-ex/lib/hal_c2/plugins/bundled.ex (HalC2.Plugins.Bundled.AcpAgent and the stand-ins)
#   apps/server-ex/lib/hal_c2/plugins.ex (provider/1 routes an instance to its driver's plugin)
#   apps/server-ex/lib/hal_c2/orchestration.ex (runtime/1 runs a bundled plugin's agent on the core engine)
#   plugins/<id>/plugin.json and plugins/<id>/mc/*.ex for each of the six packages
#   apps/desktop-ljos/shell/tests/hub/provider_settings.rs (the phone, mobile-ljos, shares that crate)
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/acp-provider-packages.feature

Feature: The ACP providers ship as plugin packages
  Cursor, Antigravity, Pi, Muse Code, OpenCode and the ACP registry each ship as a
  bundled plugin package, as Grok does. The ACP engine and each agent's protocol
  stay in the core; the package is what offers the provider. Instances saved
  before the move keep working with their settings untouched, and with a package
  off or absent its provider is not offered, its threads refuse a new turn naming
  the missing provider, and nothing else changes.

  @mc
  Rule: An instance saved before its provider became a plugin keeps working

    Scenario Outline: A <provider> instance saved before it became a plugin keeps working
      Given a "<driver>" provider instance saved before its driver became a plugin
      When the MC starts with the bundled plugin package "<plugin>"
      Then the instance is offered with its settings as saved
      And a new turn on the instance starts

      @plugin-cursor
      Examples: Cursor
        | provider | driver | plugin |
        | Cursor   | cursor | cursor |

      @plugin-antigravity
      Examples: Antigravity
        | provider    | driver      | plugin      |
        | Antigravity | antigravity | antigravity |

      @plugin-pi
      Examples: Pi
        | provider | driver | plugin |
        | Pi       | pi     | pi     |

      @plugin-muse
      Examples: Muse Code
        | provider  | driver | plugin |
        | Muse Code | muse   | muse   |

      @plugin-opencode
      Examples: OpenCode
        | provider | driver   | plugin   |
        | OpenCode | opencode | opencode |

      @plugin-acp-registry
      Examples: ACP registry
        | provider     | driver      | plugin       |
        | ACP registry | acpRegistry | acp-registry |

  @mc
  Rule: With a provider's plugin absent, it is not offered and nothing else changes

    Scenario Outline: With the <provider> plugin absent, its instances are not offered
      Given a "<driver>" provider instance saved before its driver became a plugin
      And an MC with no "<plugin>" plugin
      Then the "<driver>" driver is not offered as a provider
      And a new turn on the instance is refused naming the missing provider
      And Claude and Codex are still offered

      @plugin-cursor
      Examples: Cursor
        | provider | driver | plugin |
        | Cursor   | cursor | cursor |

      @plugin-antigravity
      Examples: Antigravity
        | provider    | driver      | plugin      |
        | Antigravity | antigravity | antigravity |

      @plugin-pi
      Examples: Pi
        | provider | driver | plugin |
        | Pi       | pi     | pi     |

      @plugin-muse
      Examples: Muse Code
        | provider  | driver | plugin |
        | Muse Code | muse   | muse   |

      @plugin-opencode
      Examples: OpenCode
        | provider | driver   | plugin   |
        | OpenCode | opencode | opencode |

      @plugin-acp-registry
      Examples: ACP registry
        | provider     | driver      | plugin       |
        | ACP registry | acpRegistry | acp-registry |

  @mc
  Rule: Turning a provider's plugin off stops offering it and nothing else

    Scenario Outline: Turning the <provider> plugin off stops offering it
      Given the bundled plugin package "<plugin>"
      When the user disables the "<plugin>" plugin
      Then the "<driver>" driver is not offered as a provider
      And Claude keeps working

      @plugin-cursor
      Examples: Cursor
        | provider | driver | plugin |
        | Cursor   | cursor | cursor |

      @plugin-antigravity
      Examples: Antigravity
        | provider    | driver      | plugin      |
        | Antigravity | antigravity | antigravity |

      @plugin-pi
      Examples: Pi
        | provider | driver | plugin |
        | Pi       | pi     | pi     |

      @plugin-muse
      Examples: Muse Code
        | provider  | driver | plugin |
        | Muse Code | muse   | muse   |

      @plugin-opencode
      Examples: OpenCode
        | provider | driver   | plugin   |
        | OpenCode | opencode | opencode |

      @plugin-acp-registry
      Examples: ACP registry
        | provider     | driver      | plugin       |
        | ACP registry | acpRegistry | acp-registry |

  Rule: Each package's Providers form shows the fields the package declares

    # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs, which builds
    # the form from plugins/antigravity/plugin.json and checks its fields and their order;
    # the phone (mobile-ljos) shares that crate.
    @desktop @mobile @plugin-antigravity @backlog-desktop @backlog-mobile
    Scenario: Antigravity's Providers form shows its sign-in choice and its secret API key
      Given the MC reports Antigravity's instance settings from the "antigravity" package
      When the user opens Settings → Providers
      Then Antigravity's form shows the fields the package declares, in their order, on the desktop and the phone

    # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs, which builds
    # the form from plugins/opencode/plugin.json and checks its fields and their order;
    # the phone (mobile-ljos) shares that crate.
    @desktop @mobile @plugin-opencode @backlog-desktop @backlog-mobile
    Scenario: OpenCode's Providers form keeps its server password secret
      Given the MC reports OpenCode's instance settings from the "opencode" package
      When the user opens Settings → Providers
      Then OpenCode's form shows the fields the package declares, in their order, on the desktop and the phone

    # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs, which builds
    # the form from plugins/acp-registry/plugin.json and checks its fields and their order;
    # the phone (mobile-ljos) shares that crate.
    @desktop @mobile @plugin-acp-registry @backlog-desktop @backlog-mobile
    Scenario: The ACP registry's Providers form keeps its distribution choice hidden
      Given the MC reports the ACP registry's instance settings from the "acp-registry" package
      When the user opens Settings → Providers
      Then the ACP registry's form shows the fields the package declares, in their order, on the desktop and the phone
