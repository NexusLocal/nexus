# Nexus in Homebrew

```sh
brew install --cask nexuslocal/tap/nexus-app
```

[Nexus](https://github.com/NexusLocal/nexus) is a free and open source app for local development on the
Mac. It needs a Mac with Apple silicon and macOS 27 or later.

- **Trust:** Homebrew can ask if it may trust Nexus. Press `y`. Does it stop with "untrusted tap"
  instead? Then run `brew trust --cask nexuslocal/tap/nexus-app` and try again.
- **You have Nexus already:** you do not need Homebrew, because Nexus updates itself. Do you want Homebrew
  to take over your app? First turn on your terminal app in System Settings > Privacy & Security > App
  Management. Then run `brew install --cask --adopt nexuslocal/tap/nexus-app`.
- **Updates:** Nexus updates itself. `brew upgrade` works too.
- **Removal:** `brew uninstall --cask nexus-app` also removes the DNS files, the root certificate and the
  background services of Nexus. Your packages and databases stay in
  `~/Library/Application Support/Nexus`.

The release script of Nexus writes this repository. Send a problem or a wish to the
[issues of Nexus](https://github.com/NexusLocal/nexus/issues).
