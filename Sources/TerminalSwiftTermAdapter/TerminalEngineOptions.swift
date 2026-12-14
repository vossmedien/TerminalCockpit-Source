import Foundation

/// Terminal data path v2 switches (ADR 0038, Stufe 5). The app reads them with `current()`:
/// every switch is on unless its key is set to false (or 0), which is the way back to the
/// previous behaviour: background parsing and the single emulator since TC#82, the renderer
/// pool with its warm set and the reveal from the headless state since TC#83. The memberwise
/// defaults stay off, so a test names the variant it exercises.
public struct TerminalEngineOptions: Equatable, Sendable {
    public static let backgroundParseKey = "cockpit.terminal.background-parse"
    public static let singleEmulatorKey = "cockpit.terminal.single-emulator"
    public static let rendererPoolSecondsKey = "cockpit.terminal.renderer-pool-seconds"
    public static let rendererWarmCountKey = "cockpit.terminal.renderer-warm-count"
    public static let rendererHydrateKey = "cockpit.terminal.renderer-hydrate"
    /// Orca parks a hidden terminal after 30 s (PERF_ARCHITEKTUR_T3_ORCA §4.4).
    public static let defaultRendererPoolSeconds = 30
    /// The most recently hidden renderers kept intact past the pool delay (4 to 6 per TC#83).
    public static let defaultRendererWarmCount = 6

    /// The headless emulator parses on its own queue instead of the main thread.
    public var parsesInBackground: Bool
    /// A live renderer is the only emulator that parses; the headless one catches up when the
    /// renderer goes out of view, so visible tiles no longer parse every byte twice.
    public var usesSingleEmulator: Bool
    /// After this long out of view a renderer drops its screen and pending output and is rebuilt
    /// when shown again; nil keeps hidden renderers intact.
    public var rendererPoolDelay: Duration?
    /// This many of the most recently hidden renderers skip the pool delay (for a bounded time,
    /// see `TerminalRendererParking`); 0 pools every hidden renderer after the delay.
    public var rendererWarmCount: Int
    /// A rebuilt renderer copies its screen, scrollback and cursor from the headless emulator
    /// instead of parsing the recorded output again.
    public var hydratesFromHeadless: Bool

    public init(
        parsesInBackground: Bool = false,
        usesSingleEmulator: Bool = false,
        rendererPoolDelay: Duration? = nil,
        rendererWarmCount: Int = 0,
        hydratesFromHeadless: Bool = false,
    ) {
        self.parsesInBackground = parsesInBackground
        self.usesSingleEmulator = usesSingleEmulator
        self.rendererPoolDelay = rendererPoolDelay
        self.rendererWarmCount = max(0, rendererWarmCount)
        self.hydratesFromHeadless = hydratesFromHeadless
    }

    /// Read once per tile start by the app's composition root. A missing key means on;
    /// `defaults write de.exampleorg.TerminalCockpit cockpit.terminal.background-parse -bool false`
    /// (likewise `single-emulator`, `renderer-hydrate`) turns one off again from the next tile
    /// start, `renderer-pool-seconds -int 0` keeps hidden renderers and `renderer-warm-count -int 0`
    /// pools every hidden one after the delay.
    public static func current(_ defaults: UserDefaults = .standard) -> Self {
        let seconds = integer(rendererPoolSecondsKey, in: defaults, missing: defaultRendererPoolSeconds)
        return Self(
            parsesInBackground: enabled(backgroundParseKey, in: defaults),
            usesSingleEmulator: enabled(singleEmulatorKey, in: defaults),
            rendererPoolDelay: seconds > 0 ? .seconds(seconds) : nil,
            rendererWarmCount: integer(rendererWarmCountKey, in: defaults, missing: defaultRendererWarmCount),
            hydratesFromHeadless: enabled(rendererHydrateKey, in: defaults),
        )
    }

    private static func enabled(_ key: String, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }

    private static func integer(_ key: String, in defaults: UserDefaults, missing: Int) -> Int {
        defaults.object(forKey: key) == nil ? missing : defaults.integer(forKey: key)
    }
}
