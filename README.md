# Terminal Cockpit

Terminal Cockpit is a native macOS workspace for supervising and coordinating CLI agent sessions. It uses the runtimes' documented protocols where available.

## Scope

The app offers project and session views, agent status, account-aware runtime controls, and release-oriented workflows. It can integrate with local and remote runtimes that the operator configures. This source distribution contains no credentials, account profiles, session transcripts, customer projects, diagnostic exports, or runtime databases.

## Requirements

- macOS 26 or later
- Xcode 27.1 or later
- Swift 6
- XcodeGen for regenerating the Xcode project from `project.yml`

## Inspect the source and generate the projects

The source archive intentionally omits organization-specific build and deployment scripts. It is suitable for code review and package-level validation:

```sh
swift package dump-package
xcodegen generate --spec project.yml
(cd CompanionApp && xcodegen generate --spec project.yml)
```

Open the generated TerminalCockpit project in Xcode and choose the TerminalCockpit scheme. The optional iOS companion has a separate project. Replace the sample team identifier (XXXXXXXXXX), bundle IDs, app groups and CloudKit settings with your own before signing. Mail accounts, host names and workspace paths are examples. Review them before connecting a runtime. The issue link opens a public tracker. Keep diagnostic data private.

This source snapshot includes the legacy PTY helper script. Internal test suites, signing profiles, deployment tools and session evidence are omitted. No compiled release or complete build verification is provided.

## Privacy and security

Read [PRIVACY.md](PRIVACY.md) and [SECURITY.md](SECURITY.md) before using the app with real accounts or projects. Keep access tokens in the system keychain or in the runtime's own credential store. Do not add credentials, exports, runtime state, or customer files to this repository.

## License

Terminal Cockpit is licensed under GPL-3.0-or-later. See [LICENSE](LICENSE). Third-party components are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
