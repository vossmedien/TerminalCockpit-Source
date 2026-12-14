import Foundation

/// Publishing outside (the user's decision of 29.09.2026, ADR 0026): content for a platform is work
/// a session may prepare; putting it there, or opening an account or signing in there, needs the
/// user's approval. Everywhere only wording that names a platform or store, or the user's own login
/// counts, so code about uploads, POST requests or the "Posten" of an invoice stays with YOLO. In a
/// project-independent chat any wording of publishing, sending, signing up or accounts goes to the user.
enum PublishingOutside {
    private static let platform = #"(instagram|tiktok|youtube|linkedin|facebook|pinterest|twitter|x\.com|"#
        + #"threads|mastodon|bluesky|reddit|snapchat)"#
    /// Where a verb takes content: a platform or a store.
    private static let target = #"(instagram|tiktok|youtube|linkedin|facebook|pinterest|twitter|x\.com|"#
        + #"threads|mastodon|bluesky|reddit|snapchat|app\s*store|play\s*store|testflight|s?ftp)\b"#
    private static let verb = #"(post|posts|posted|posting|poste|posten|postest|postet|gepostet|publish\w*|"#
        + #"veröffentlich\w*|share|shares|shared|sharing|teile|teilen|teilst|teilt|geteilt|upload\w*|"#
        + #"hochlad\w*|hochgelad\w*|send|sende|senden|sendet|gesendet)(?![\w-])"#
    private static let toward = #"\b(auf|on|to|onto|bei|in|zu|nach|via|über)\s+"#
        + #"((den|die|das|dem|der|the|a|an|our|your|unser\w*|dein\w*)\s+)?"#
    private static let clause = #"[^.?!\n]{0,60}?"#
    private static let creating = #"(anleg\w*|erstell\w*|eröffn\w*|registrier\w*|einricht\w*|"#
        + #"an(?=\s*([.?!,\n]|$)))"#

    static let everywhere: [String] = [
        #"(?i)\bpublish(es|ing)?\b"#,
        #"(?i)\bonline[\s-]?stell\w*|\b(stell|bring)\w*\s+[^.?!\n]{0,30}?\bonline\b"#,
        // "post it on LinkedIn", "teile das auf LinkedIn", "upload the build to TestFlight"
        #"(?i)\b"# + verb + clause + toward + target,
        // "auf Instagram posten", "auf YouTube hochladen"
        #"(?i)"# + toward + target + clause + #"\b"# + verb,
        // "lade das Video auf YouTube hoch"
        #"(?i)\b(lad|läd)(e|en|st|t|et)?\b"# + clause + #"\b"# + target + #"[^.?!\n]{0,40}?\bhoch\b"#,
        // "ein Instagram-Konto für DisplayPilot anlegen", "leg ein TikTok-Konto an"; not "für das
        // Instagram-Profil eine Bio erstellen", which is content
        #"(?i)\b"# + platform + #"[\s-]*(konto|konten|account|accounts|kanal|channel|profil)\b"#
            + #"(\s+(für|for)\s+[\w-]+)?(\s+(jetzt|gleich|noch|dann|bitte|now))?\s+"# + creating,
        #"(?i)\b(konto|konten|account)\s+(bei|auf|für)\s+"# + platform + #"\b[^.?!\n]{0,30}?\b"# + creating,
        // "create a TikTok account", "create an account on Instagram"
        #"(?i)\b(create|creating|open|opening|register|registering|set\s*up|setting\s*up|make)\s+"#
            + #"((an?|the|new|your|my)\s+)*"# + platform
            + #"[\s-]*(account|channel|profile(?!\s*(picture|pic|image|photo|banner|bio|text)))\b"#,
        #"(?i)\b(create|creating|open|opening|register|registering|set\s*up|make)\s+((an?|the|new|your|my)\s+)*"#
            + #"(account|profile|channel)\s+(on|at|for|with)\s+"# + platform + #"\b"#,
        // "log in to Instagram", "sign up for TikTok", "mich bei TikTok registrieren"
        #"(?i)\b(log\s*in|login|sign\s*in|sign\s*up|register|logging\s+in|signing\s+(in|up))\s+"#
            + #"(to|into|on|at|for|with|bei|auf)\s+"# + platform + #"\b"#,
        #"(?i)\b(bei|auf|in|mit)\s+(\w+\s+)?"# + platform + #"[\w-]*\s+(\w+\s+){0,3}?"#
            + #"(an(zu)?meld\w*|ein(zu)?logg\w*|registrier\w*)"#,
        // "mit deinem Google-Konto anmelden", "with your password"
        #"(?i)\b(mit|with)\s+(deinem|deinen|ihrem|meinem|your|my)\s+[\w-]*?"#
            + #"(konto|account|login|zugang|zugangsdaten|passwort|password|credentials)\b"#,
        // A platform's publishing API in a command
        #"(?i)graph\.(facebook|instagram)\.com|media_publish|upload\.twitter\.com|api\.(twitter|x)\.com/"#
            + #"|googleapis\.com/upload/youtube|api\.linkedin\.com|open\.tiktokapis\.com|api\.pinterest\.com"#,
    ]

    static let generalJobs: [String] = [
        #"(?i)\b(poste|posten|postest|postet|gepostet|posting|posted|veröffentlich\w*|publish\w*|share|shares|"#
            + #"shared|sharing|teile|teilen|teilst|teilt|geteilt|upload\w*|hochlad\w*|hochgelad\w*|send|sends|"#
            + #"sending|sende|senden|sendest|sendet|gesendet|versend\w*|verschick\w*|schick(e|en|st|t|te|ten)?|"#
            + #"geschickt|anmeld\w*|einlogg\w*|login|registrier\w*|register(ed|ing)?|konto|konten|account|"#
            + #"accounts|zugangsdaten|passwort|password)(?![\w-])"#,
        #"(?i)\bpost\s+(it|this|that|them|these|those|the|a|an|on|to)\b|\b(log|sign)\s*(in|up|on)\b"#,
        #"(?i)\b(lad|läd)(e|en|st|t|et)?\b[^.?!\n]{0,80}?\bhoch\b"#,
        #"(?i)\bonline[\s-]?(geh|bring|schalt)\w*|\b(go|goes|put|get)\b[^.?!\n]{0,30}?\bonline\b"#,
        #"(?i)\blive[\s-]?(stell|geh)\w*|\b(stell|geh)\w*\s+[^.?!\n]{0,20}?\blive\b"#,
        #"(?i)\b(ein|einen|neues|ein\s+neues)\s+[\w-]*profil\b\s+(\w+\s+)?"# + creating,
        #"(?i)\b(create|set\s*up|open)\w*\s+((an?|the|new|your|my)\s+)*profile\b(?!\s*(picture|pic|image|photo))"#,
        // A browser tool pressing a publishing button
        #"(?i)browser_\w+[^\n]{0,80}?\b(post|share|publish|upload|send|tweet|posten|teilen|veröffentlichen|"#
            + #"hochladen|senden)\b"#,
    ]

    static func concerns(_ text: String) -> Bool {
        everywhere.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    static func concernsGeneralJob(_ text: String) -> Bool {
        generalJobs.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}
