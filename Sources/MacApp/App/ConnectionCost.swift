import Foundation
import Network
import Observation

/// Whether the Mac's connection costs per byte, as macOS sees it: a phone's hotspot (or another connection macOS
/// marks as expensive), or a network the user put in Low Data Mode. Used so links don't start downloading behind
/// the start window on such a connection.
@MainActor
@Observable
final class ConnectionCost {
    private(set) var isMetered = false
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let metered = path.status == .satisfied && (path.isExpensive || path.isConstrained)
            Task { @MainActor in
                if self?.isMetered != metered { self?.isMetered = metered }
            }
        }
        monitor.start(queue: DispatchQueue(label: "connection-cost", qos: .utility))
    }
}
