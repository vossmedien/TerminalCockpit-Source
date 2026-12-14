import Foundation

/// The other Mac's copy of an account folder gets the answers this Mac records before every start
/// (`ClaudeIsolatedConfiguration`, `ClaudeWorkspaceTrust`): onboarding done, bypass warning answered,
/// the worktree trusted. Otherwise the remote tile stops at a first-run dialog nobody answers.
/// Existing choices and every other key stay; an unreadable file stays untouched.
public struct RemoteClaudeConfiguration: Sendable {
    public let site: RemoteHostSite

    public init(site: RemoteHostSite) {
        self.site = site
    }

    public func prepare(configurationDirectory: String, workingDirectory: String) throws {
        try RemoteCommandRunner(site: site).remote(
            #"/usr/bin/python3 -I -c "$1" "$2" "$3""#, [Self.script, configurationDirectory, workingDirectory],
        )
    }

    static let script = """
    import json, os, sys
    folder, project = sys.argv[1], sys.argv[2]
    def update(name, change):
        path = os.path.join(folder, name)
        root = {}
        if os.path.exists(path):
            try:
                with open(path) as handle:
                    root = json.load(handle)
            except Exception:
                return
        before = json.dumps(root, sort_keys=True)
        change(root)
        if json.dumps(root, sort_keys=True) == before:
            return
        os.makedirs(folder, mode=0o700, exist_ok=True)
        with open(path + ".next", "w") as handle:
            json.dump(root, handle, indent=2)
        os.chmod(path + ".next", 0o600)
        os.replace(path + ".next", path)
    def account(root):
        root["hasCompletedOnboarding"] = True
        root["hasCompletedClaudeInChromeOnboarding"] = True
        root["resumeReturnDismissed"] = True
        root.setdefault("claudeInChromeDefaultEnabled", False)
        root.setdefault("projects", {}).setdefault(project, {})["hasTrustDialogAccepted"] = True
    def settings(root):
        root["skipDangerousModePermissionPrompt"] = True
    update(".claude.json", account)
    update("settings.json", settings)
    """
}
