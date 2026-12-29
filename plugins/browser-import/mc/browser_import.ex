defmodule HalC2Plugins.BrowserImport do
  @moduledoc """
  Imports cookies from a browser already installed on this machine into a
  HAL-C2 browser profile. The page asks which browsers can be imported from
  (`sources`), which profiles the cookies can go into (`profiles`), and to
  run an import (`import`); nothing is kept between calls, and nothing is
  scanned until the page asks. The cookies are written through the host
  (`browserProfiles:writeCookies`): profiles are core's, and with this plugin
  off they and their cookies are as they were.

  A Firefox-family store holds its cookies in the clear and is read here
  (`HalC2Plugins.BrowserImport.Firefox`). A Chromium store's cookies are
  encrypted under a key the system keyring holds, and Safari's are in its
  binary cookie file: reading those is the backlog the ledger names
  (`features/settings/browser-import.feature`), so an import from them
  reports the store could not be read rather than pretending. Discovery
  already finds them, and `native/` holds the keyring reader that reading
  will use on Linux.

  `config :hal_c2, :browser_import, home: dir` looks for the browsers under
  `dir` instead of the user's home, as the tests do.
  """
  @behaviour HalC2.Plugins.Extension

  alias HalC2.Plugins.Host
  alias HalC2Plugins.BrowserImport.{Firefox, Sources}

  @id "browser-import"

  # What the user is told when an import cannot continue, by reason. Kept
  # with the plugin: the page shows the sentence, the reason stays here.
  @copy %{
    "notInstalled" => "Not installed on this machine.",
    "needsKeychainApproval" => "Needs Keychain access to read its cookies.",
    "keychainItemMissing" =>
      "No encryption key in your Keychain — sign in to that browser once, then retry.",
    "needsFullDiskAccess" =>
      "Give HAL-C2 Full Disk Access in System Settings › Privacy & Security, then retry.",
    "browserRunning" => "Quit the browser first so its cookie database can be read.",
    "unsupportedPlatform" => "Importing from this browser isn't possible on this platform.",
    "keychainUnavailable" =>
      "The system keyring could not be accessed. Make sure your desktop keyring is running and unlocked, then retry.",
    "unknownSource" => "That browser is no longer available to import from.",
    "unknownSourceProfile" => "That browser profile no longer exists.",
    "sessionUnavailable" => "The target profile could not be opened.",
    "profileNotSaved" =>
      "The cookies were imported, but the new profile couldn't be saved. Try again.",
    "profileLimitReached" =>
      "You've reached the profile limit. Delete a profile or import into an existing one.",
    "readFailed" => "The browser's cookie database could not be read."
  }

  @impl HalC2.Plugins.Extension
  # Refused by the host, before any browser is looked at, where the machine's policy
  # turns the import off.
  def call("sources", _input, _context) do
    with {:ok, _profiles} <- Host.browser_profiles(@id, "list", %{}),
         do: {:ok, %{"sources" => Sources.sources(home(), Sources.os())}}
  end

  def call("profiles", _input, _context) do
    Host.browser_profiles(@id, "list", %{})
  end

  def call(
        "import",
        %{
          "sourceId" => source_id,
          "sourceProfileDirectory" => directory,
          "targetProfileId" => target
        },
        _context
      )
      when is_binary(source_id) and is_binary(directory) and is_binary(target) do
    case import(source_id, directory, target) do
      {:ok, result} -> {:ok, Map.put(result, "targetProfileId", target)}
      # The host's own sentence names the profile, which serves the user
      # better than a general one.
      {:error, {:message, message}} -> {:error, message}
      {:error, reason} -> {:error, @copy[reason] || @copy["readFailed"]}
    end
  end

  def call(method, _input, _context), do: {:error, "browser-import has no method #{method}."}

  defp import(source_id, directory, target) do
    with {:listed, {:ok, _profiles}} <- {:listed, Host.browser_profiles(@id, "list", %{})},
         {:ok, %{family: family, store: store}} <-
           Sources.resolve(home(), Sources.os(), source_id, directory),
         {:ok, cookies} <- read(family, store) do
      case Host.browser_profiles(@id, "putCookies", %{"profileId" => target, "cookies" => cookies}) do
        {:ok, result} -> {:ok, result}
        {:error, message} -> {:error, {:message, message}}
      end
    else
      {:listed, {:error, message}} -> {:error, {:message, message}}
      {:error, :unknown_source} -> {:error, "unknownSource"}
      {:error, :unknown_profile} -> {:error, "unknownSourceProfile"}
      {:error, :read_failed} -> {:error, "readFailed"}
    end
  end

  defp read(:firefox, store), do: Firefox.read(store)

  # Chromium and Safari stores cannot be read yet (see the moduledoc).
  defp read(_family, _store), do: {:error, :read_failed}

  defp home,
    do: Application.get_env(:hal_c2, :browser_import)[:home] || System.user_home!()
end
