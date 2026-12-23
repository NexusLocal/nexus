# Nexus in Homebrew

```sh
brew install --cask nexuslocal/tap/nexus-app
```

[Nexus](https://github.com/NexusLocal/nexus) is a free and open source app for local development on the
Mac. It needs a Mac with Apple silicon and macOS 27 or later.

- **You have Nexus already:** add `--adopt`. Homebrew then takes over your app and changes nothing.
- **Updates:** Nexus updates itself. `brew upgrade` works too.
- **Removal:** `brew uninstall --cask nexus-app` also removes the DNS files, the root certificate and the
  background services of Nexus. Your packages and databases stay in
  `~/Library/Application Support/Nexus`.

The release script of Nexus writes this repository. Send a problem or a wish to the
[issues of Nexus](https://github.com/NexusLocal/nexus/issues).
