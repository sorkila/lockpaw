cask "lockpaw" do
  version "1.8.1"
  sha256 "a36ceab419c28f8dfe91fabd1b82baefbd8139c6c2eb1ca1addaf972b704dad9"

  url "https://github.com/sorkila/lockpaw/releases/download/v#{version}/Lockpaw.dmg"
  name "Lockpaw"
  desc "Cover the screen while AI agents keep running"
  homepage "https://getlockpaw.com/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sonoma

  app "Lockpaw.app"

  uninstall launchctl: "com.eriknielsen.lockpaw.helper",
            quit:      "com.eriknielsen.lockpaw"

  zap trash: [
    "~/Library/Caches/com.eriknielsen.lockpaw",
    "~/Library/HTTPStorages/com.eriknielsen.lockpaw",
    "~/Library/Preferences/com.eriknielsen.lockpaw.plist",
  ]
end
