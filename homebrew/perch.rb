cask "perch" do
  version "__VERSION__"
  sha256 "__SHA256__"

  url "https://github.com/ishanmalu/Perch/releases/download/v#{version}/Perch-#{version}.dmg",
      verified: "github.com/ishanmalu/Perch/"
  name "Perch"
  desc "Menu bar utility for window tiling, clipboard history, and system tools"
  homepage "https://github.com/ishanmalu/Perch"

  livecheck do
    url :url
    strategy :github_latest
  end

  # Minimum version; the string form is deprecated in current Homebrew.
  depends_on macos: :sonoma

  app "Perch.app"

  uninstall quit: "com.ishanmalu.perch"

  # The charge-limit helper goes here and not in `uninstall`, which Homebrew
  # also runs on every upgrade and would switch the limit off each time.
  zap launchctl: "com.ishanmalu.perch.charge",
      delete:    [
        "/Library/Application Support/Perch",
        "/Library/LaunchDaemons/com.ishanmalu.perch.charge.plist",
      ],
      trash:     [
        "~/Library/Application Support/Perch",
        "~/Library/Caches/com.ishanmalu.perch",
        "~/Library/Preferences/com.ishanmalu.perch.plist",
      ]

  caveats <<~EOS
      Perch is signed with its own certificate but not notarized, which needs a
      paid Apple Developer account. macOS therefore quarantines the download and
      refuses the first launch. Clear the flag:

        xattr -dr com.apple.quarantine "#{appdir}/Perch.app"

      Without a terminal: open Perch, dismiss the warning, then System Settings ->
      Privacy & Security -> Open Anyway. On macOS 15 and later, Control-clicking
      the app no longer offers this.

      Window management, the switcher and the cleaning modes need permission
      under System Settings -> Privacy & Security. The page is "Accessibility"
      up to macOS 26 and "System & App Protection Override" from macOS 27.3.

      If you use the battery charge limit, turn it off in Perch before
      uninstalling, or uninstall with --zap. Its helper stays otherwise.
    EOS
end
