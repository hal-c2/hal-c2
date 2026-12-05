defmodule HalC2.Steps.Plugins.HostBrowserProfiles do
  @moduledoc """
  Steps for `features/plugins/host-browser-profiles.feature`: the `host-probe`
  plugin (`HalC2.Steps.Support.PluginHost`) calls `Host.browser_profiles/3`,
  the user has a profile of their own in settings, and the checks read the
  profile's jar as core does (`HalC2.BrowserProfiles.cookies/1`) — a plugin
  is never handed it.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.Support.PluginHost
  alias HalC2.Test.Mc.World

  @work %{"id" => "profile-work", "name" => "Work", "kind" => "persistent"}

  step "an MC with the browser profile {string} beside the built-in profiles",
       %{args: [_name]} = context do
    context
    |> Fixtures.ensure()
    |> write(fn settings ->
      settings
      |> Map.put("browserProfiles", [@work])
      |> Map.put("browserDefaultProfileId", @work["id"])
    end)
  end

  # --- listing -------------------------------------------------------------------

  step "it lists the browser profiles", context do
    PluginHost.call(context, "browser_profiles", "list", %{})
  end

  step "it is told the profiles {string} and {string}, and that {string} is the default",
       %{args: [one, two, default]} = context do
    assert {:ok, %{"profiles" => profiles, "defaultProfileId" => default_id}} = context.reply
    names = Enum.map(profiles, & &1["name"])
    assert one in names and two in names
    assert Enum.find(profiles, &(&1["id"] == default_id))["name"] == default
    context
  end

  step "incognito is listed as incognito, so it knows cookies cannot be kept there", context do
    assert {:ok, %{"profiles" => profiles}} = context.reply
    assert Enum.find(profiles, &(&1["id"] == "incognito"))["kind"] == "incognito"
    context
  end

  # --- writing -------------------------------------------------------------------

  step "it writes a secure, HTTP-only cookie {string} for {string} into {string}",
       %{args: [name, domain, profile]} = context do
    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => profile_id(profile),
      "cookies" => [
        %{
          "name" => name,
          "value" => "s3cr3t-value",
          "domain" => domain,
          "path" => "/",
          "secure" => true,
          "httpOnly" => true
        }
      ]
    })
  end

  step "it wrote the cookie {string} for {string} with the value {string} into {string}",
       %{args: [name, domain, value, profile]} = context do
    write!(context, profile, [cookie(name, value, domain)])
  end

  step "it writes the cookie {string} for {string} with the value {string} into {string}",
       %{args: [name, domain, value, profile]} = context do
    write!(context, profile, [cookie(name, value, domain)])
  end

  step "it wrote a cookie for {string} into {string}", %{args: [domain, profile]} = context do
    write!(context, profile, [cookie("session", "value", domain)])
  end

  step "it writes into {string} one good cookie for {string} and one whose domain is empty",
       %{args: [profile, domain]} = context do
    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => profile_id(profile),
      "cookies" => [cookie("good", "value", domain), cookie("bad", "value", "")]
    })
  end

  step "it writes into {string} a cookie for {string} that expired last year",
       %{args: [profile, domain]} = context do
    expired =
      cookie("old", "value", domain)
      |> Map.put(
        "expiresAt",
        DateTime.utc_now() |> DateTime.add(-365, :day) |> DateTime.to_iso8601()
      )

    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => profile_id(profile),
      "cookies" => [expired]
    })
  end

  step "it writes a cookie into the incognito profile", context do
    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => "incognito",
      "cookies" => [cookie("session", "value", ".example.com")]
    })
  end

  step "it writes a cookie into the profile {string}", %{args: [profile]} = context do
    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => profile_id(profile),
      "cookies" => [cookie("session", "value", ".example.com")]
    })
  end

  step "it writes a cookie into {string}", %{args: [profile]} = context do
    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => profile_id(profile),
      "cookies" => [cookie("session", "value", ".example.com")]
    })
  end

  step "it writes more cookies into {string} than one write may carry",
       %{args: [profile]} = context do
    cookies =
      for i <- 1..(HalC2.BrowserProfiles.max_cookies() + 1),
          do: cookie("c#{i}", "value", ".example.com")

    PluginHost.call(context, "browser_profiles", "putCookies", %{
      "profileId" => profile_id(profile),
      "cookies" => cookies
    })
  end

  step "it clears the cookies of {string}", %{args: [profile]} = context do
    PluginHost.call(context, "browser_profiles", "clearCookies", %{
      "profileId" => profile_id(profile)
    })
  end

  step "clearing them again still succeeds", context do
    assert {:ok, %{"cleared" => true}} = context.reply

    {_, context} =
      PluginHost.call!(context, "browser_profiles", "clearCookies", %{
        "profileId" => profile_id("Work")
      })

    context
  end

  # --- what the MC says ------------------------------------------------------------

  step "the MC tells it {int} cookie was written and none skipped",
       %{args: [count]} = context do
    assert {:ok, %{"imported" => ^count, "skipped" => 0}} = context.reply
    context
  end

  step "the MC tells it {int} cookie was written and {int} skipped",
       %{args: [imported, skipped]} = context do
    assert {:ok, %{"imported" => ^imported, "skipped" => ^skipped}} = context.reply
    context
  end

  step "the MC tells it no cookie was written and {int} skipped, naming {string}",
       %{args: [skipped, domain]} = context do
    assert {:ok, %{"imported" => 0, "skipped" => ^skipped, "skippedDomains" => domains}} =
             context.reply

    assert domain in domains
    context
  end

  step "the MC refuses the call saying cookies cannot be kept in an incognito profile",
       context do
    assert PluginHost.refusal(context) =~ "Cookies cannot be kept in an incognito profile."
    context
  end

  step "the MC refuses the call saying there is no browser profile {string}",
       %{args: [profile]} = context do
    assert PluginHost.refusal(context) =~ "There is no browser profile"
    assert PluginHost.refusal(context) =~ profile
    context
  end

  step "the MC refuses the call saying how many one write may carry", context do
    assert PluginHost.refusal(context) =~
             "One write may carry at most #{HalC2.BrowserProfiles.max_cookies()} cookies."

    context
  end

  # --- what the jar holds -------------------------------------------------------------

  step "the profile {string} holds that cookie, still secure and HTTP-only",
       %{args: [profile]} = context do
    assert [%{"name" => "session", "secure" => true, "httpOnly" => true}] =
             HalC2.BrowserProfiles.cookies(profile_id(profile))

    context
  end

  step "the profile {string} holds one such cookie, with the value {string}",
       %{args: [profile, value]} = context do
    assert [%{"value" => ^value}] = HalC2.BrowserProfiles.cookies(profile_id(profile))
    context
  end

  step "the profile {string} holds only the cookie for {string}",
       %{args: [profile, domain]} = context do
    assert [%{"domain" => ^domain}] = HalC2.BrowserProfiles.cookies(profile_id(profile))
    context
  end

  step "the profile {string} holds no cookies", %{args: [profile]} = context do
    assert HalC2.BrowserProfiles.cookies(profile_id(profile)) == []
    context
  end

  step "no cookie is in the settings document", context do
    refute JSON.encode!(HalC2.Settings.settings()) =~ "s3cr3t-value"
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  defp cookie(name, value, domain),
    do: %{"name" => name, "value" => value, "domain" => domain, "path" => "/"}

  defp write!(context, profile, cookies) do
    {_, context} =
      PluginHost.call!(context, "browser_profiles", "putCookies", %{
        "profileId" => profile_id(profile),
        "cookies" => cookies
      })

    context
  end

  # A profile by the name the scenario gives it, else the words as its id.
  defp profile_id("Work"), do: @work["id"]
  defp profile_id(other), do: other

  defp write(context, fun) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings", %{})

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => fun.(settings),
        "version" => version
      })

    {_, context} = World.call!(context, "plugins.list", %{})
    context
  end
end
