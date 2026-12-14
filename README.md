# Terminal Cockpit

Terminal Cockpit is a native macOS workspace for supervising and coordinating CLI agent sessions (Claude Code, Codex, OpenCode, Antigravity and compatible runtimes) using their documented protocols.

## Download (macOS)

Ready-to-run, Apple Developer ID signed and notarized `.dmg` installers are published under **[GitHub Releases](https://github.com/vossmedien/TerminalCockpit-Source/releases/latest)**:

1. Download `TerminalCockpit-<version>-macOS-arm64.dmg` (check `SHA256SUMS.txt` if desired).
2. Open the DMG and drag **Terminal Cockpit.app** into **Applications**.
3. Launch Terminal Cockpit. The public release starts with a clean local state and contains no preconfigured accounts, servers, credentials, or personal workspace data.

## Requirements

- macOS 26 or later (Apple Silicon)
- For building from source: Xcode 27.1+, Swift 6, and [XcodeGen](https://github.com/yonaskolb/XcodeGen)

## Build from source

```sh
git clone https://github.com/vossmedien/TerminalCockpit-Source.git
cd TerminalCockpit-Source
xcodegen generate --spec project.yml
xcodebuild -project TerminalCockpit.xcodeproj -scheme TerminalCockpit \
  -configuration Release -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES DEVELOPMENT_TEAM= build
```

For the optional iOS companion project:

```sh
(cd CompanionApp && xcodegen generate --spec project.yml)
```

Replace the placeholder team identifier (`XXXXXXXXXX`), bundle IDs (`de.exampleorg.*`), app groups and CloudKit identifiers with your own before signing with Apple capabilities.

## Scope & Privacy

This public repository is synchronized continuously from the development repository through an automated allowlist and secret/privacy gate. Private Git history, personal workspace paths, credentials, internal session transcripts, and organization-only deployment scripts are excluded.

Read [PRIVACY.md](PRIVACY.md) and [SECURITY.md](SECURITY.md) before connecting real accounts or projects.

## Contributing & Forks

Forks, issues, and pull requests are welcome under the terms of the GPL-3.0-or-later license. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Terminal Cockpit is licensed under **GPL-3.0-or-later**. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
