import Foundation

/// The per-project release channel (ADR 0041): queue, single lease, collective candidate and status.
enum ReleaseChannelToolDefinitions {
    static let names: Set<String> = [
        "cockpit_release_status", "cockpit_release_enqueue", "cockpit_release_dequeue", "cockpit_release_lease",
        "cockpit_release_candidate",
    ]

    static var tools: [[String: Any]] {
        [status, enqueue, dequeue, lease, candidate]
    }

    private static var base: [String: Any] {
        [
            "cwd": ["type": "string", "description": "Exact absolute working directory inside the project's checkout"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
        ]
    }

    private static func tool(_ name: String, _ description: String, _ extra: [String: Any], _ required: [String])
        -> [String: Any] {
        [
            "name": name, "description": description,
            "inputSchema": DelegationToolDefinitions.schema(
                properties: base.merging(extra) { $1 }, required: ["cwd"] + required,
            ),
        ]
    }

    private static var status: [String: Any] {
        tool(
            "cockpit_release_status",
            "Reads the project's release channel: lease holder and expiry, queued branches with owner, lead "
                + "acceptance, evidence and last rejection, the current candidate (phase, base, content "
                + "head/tree, freeze file, build log/exit), gate states and stale_memory_helpers. "
                + "Read-only for every caller.",
            [:], [],
        )
    }

    private static var enqueue: [String: Any] {
        tool(
            "cockpit_release_enqueue",
            "Queues one integration-ready branch after lead acceptance and pre-checks. The branch tip must equal "
                + "commit and must not yet be contained in the release base. Queuing the same branch again "
                + "replaces its entry while it is not bound to an open candidate. Queuing is no release approval. "
                + "A gateCommand gate runs at this commit.",
            [
                "branch": ["type": "string", "minLength": 1, "maxLength": 200],
                "commit": ["type": "string", "pattern": "^[0-9a-fA-F]{7,64}$"],
                "owner": ["type": "string", "minLength": 1, "maxLength": 120, "description": "Owning session/person"],
                "accepted_by": [
                    "type": "string", "minLength": 1, "maxLength": 200,
                    "description": "Lead acceptance: lead session and short reference",
                ],
                "evidence": [
                    "type": "array", "minItems": 1, "maxItems": 20,
                    "items": ["type": "string", "minLength": 1, "maxLength": 400],
                    "description": "Supplementary evidence, e.g. E2E, tests, review, file references",
                ],
            ],
            ["branch", "commit", "owner", "accepted_by", "evidence"],
        )
    }

    private static var dequeue: [String: Any] {
        tool(
            "cockpit_release_dequeue",
            "Removes a queued entry (id or branch) not bound to an open candidate. Allowed for its submitter, "
                + "its owner or the lease holder.",
            ["entry": ["type": "string", "minLength": 1, "maxLength": 200]], ["entry"],
        )
    }

    private static var lease: [String: Any] {
        tool(
            "cockpit_release_lease",
            "Exactly one release owner per project. acquire takes a free or expired lease (or renews the own), "
                + "heartbeat extends it, release frees it, transfer hands it to to_holder (session:<uuid> or "
                + "agent:<id>). Only the holder receives the token; build scripts refuse other builds while it "
                + "is active (Scripts/release-lease-check.py).",
            [
                "action": ["type": "string", "enum": ["acquire", "heartbeat", "release", "transfer"]],
                "to_holder": ["type": "string", "minLength": 1, "maxLength": 120],
                "purpose": ["type": "string", "maxLength": 200],
            ],
            ["action"],
        )
    }

    private static var candidate: [String: Any] {
        tool(
            "cockpit_release_candidate",
            "Lease holder only. assemble merges the queued branches (or entry_ids) into a fresh candidate branch "
                + "and worktree, checks every merge for conflicts and writes the freeze file automatically; a "
                + "conflict rejects the candidate with its reason and the entries stay queued. build starts the "
                + "project's configured buildCommand (.cockpit/release.json) detached in the candidate worktree "
                + "and records exit and revision. reject returns all entries with a reason. complete marks a "
                + "built candidate delivered after the project's existing install path and removes its entries.",
            [
                "action": ["type": "string", "enum": ["assemble", "build", "reject", "complete"]],
                "label": ["type": "string", "pattern": "^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$"],
                "entry_ids": ["type": "array", "items": ["type": "string"], "maxItems": 50],
                "candidate_id": ["type": "string"],
                "reason": ["type": "string", "minLength": 1, "maxLength": 500],
                "revision": ["type": "string", "maxLength": 64, "description": "Delivered/installed revision"],
            ],
            ["action"],
        )
    }
}
