import CloudKitCompanionAdapter
import CompanionAPI
import Foundation
import LeitstandFeature
import LeitstandRelayAdapter
import Observation

/// The direct lane to the Mac through the relay in the tailnet (ADR 0064, point 8). The address comes
/// with the Mac's heartbeat. The lane is open only while the app is in front; outside the tailnet it
/// never opens and iCloud carries everything as before.
@MainActor
@Observable
final class CompanionLane {
    /// Open, and the relay reports the Mac on its side.
    private(set) var isDirect = false
    @ObservationIgnored private var connection: LeitstandRelayConnection?
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var transport: CompanionLaneTransport?
    /// Counts connections: a stopped one may still call back and must not reach its successor.
    @ObservationIgnored private var generation = 0

    /// Follows the heartbeat's address, the current connection and the app's place in front; safe to
    /// call on every tick.
    func follow(_ address: String?, transport next: CompanionLaneTransport?, inFront: Bool) async {
        let wanted = inFront && next != nil ? Self.laneURL(address) : nil
        guard wanted != url || next !== transport else { return }
        let previous = connection
        transport?.attach(nil)
        generation += 1
        url = wanted
        transport = next
        connection = nil
        isDirect = false
        await previous?.stop()
        guard url == wanted, connection == nil, let wanted else { return }
        let mine = generation
        let opened = LeitstandRelayConnection(
            // The relay asks no key on this path: the tailnet is the gate and the records are sealed
            // with the pairing keys. The client only needs a word to start.
            url: wanted, token: { "tailnet" }, onOpen: {},
            onClose: { [weak self] in self?.current(mine)?.setDirect(false) },
            onText: { [weak self] in self?.current(mine)?.received($0) },
            onState: { _ in },
        )
        connection = opened
        await opened.start()
    }

    /// `https://host/` from the heartbeat becomes `wss://host/phone`; plain HTTP only for this device itself.
    static func laneURL(_ address: String?) -> URL? {
        guard let address, var parts = URLComponents(string: address), let host = parts.host,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "localhost"].contains(host))
        else { return nil }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path = "/phone"
        parts.query = nil
        return parts.url
    }

    private func current(_ generation: Int) -> CompanionLane? {
        generation == self.generation ? self : nil
    }

    private func received(_ text: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        switch object["t"] as? String {
        case "mac": setDirect(object["online"] as? Bool == true)
        case "companion": (object["data"] as? String).map { transport?.receive($0) }
        default: break
        }
    }

    /// Records leave through the lane only while the Mac listens on the other side.
    private func setDirect(_ direct: Bool) {
        isDirect = direct
        guard direct, let connection else {
            transport?.attach(nil)
            return
        }
        transport?.attach { frame in
            guard let text = LeitstandWire.text(LeitstandCompanionFrame(data: frame)) else { return }
            Task { try? await connection.send(text) }
        }
    }
}
