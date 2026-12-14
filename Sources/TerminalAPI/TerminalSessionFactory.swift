/// Main-actor factory that keeps the concrete terminal adapter outside feature modules.
@MainActor
public struct TerminalSessionFactory {
    private let builder: @MainActor () -> any TerminalSession

    public init(_ builder: @escaping @MainActor () -> any TerminalSession) {
        self.builder = builder
    }

    public func makeSession() -> any TerminalSession {
        builder()
    }
}
