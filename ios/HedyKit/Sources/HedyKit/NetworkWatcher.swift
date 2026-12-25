import Foundation
import Network

/// Reports when the network this device uses changes in a way that can move or
/// break a connection: Wi-Fi joined or left, cellular taking over, another Wi-Fi
/// network (a different router), a VPN coming up, or connectivity lost and
/// regained. Path updates arrive in bursts during a transition, so changes are
/// reported once things have been still for `settle` seconds.
final class NetworkWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue: DispatchQueue
    private let settle: Double
    private let onChange: (_ satisfied: Bool, _ description: String) -> Void
    private var last: String?
    private var pending: DispatchWorkItem?
    private let lock = NSLock()
    private var _spare: NWInterface.InterfaceType?

    /// The kind of interface in use, if this device has another kind as well (Wi-Fi
    /// with cellular behind it): what to avoid to reach the other line.
    var toAvoid: NWInterface.InterfaceType? { lock.withLock { _spare } }

    /// `onChange` runs on `queue`; it is not called for the first path.
    init(queue: DispatchQueue, settle: Double = 0.4, onChange: @escaping (_ satisfied: Bool, _ description: String) -> Void) {
        self.queue = queue
        self.settle = settle
        self.onChange = onChange
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.cancel()
        pending?.cancel()
    }

    private func update(_ path: NWPath) {
        let kinds = path.availableInterfaces.map(\.type)
        lock.withLock { _spare = kinds.first.flatMap { first in kinds.contains { $0 != first } ? first : nil } }
        let signature = Self.signature(path)
        pending?.cancel()
        guard let last else {
            self.last = signature
            return
        }
        guard signature != last else { return }
        let satisfied = path.status == .satisfied
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.last = signature
            self.onChange(satisfied, Self.describe(path))
        }
        pending = item
        queue.asyncAfter(deadline: .now() + settle, execute: item)
    }

    /// What decides where packets go: reachability, the interfaces in order of
    /// preference (the first is the one used) and the routers behind them.
    static func signature(_ path: NWPath) -> String {
        let interfaces = path.availableInterfaces.map { "\($0.type)/\($0.name)" }.joined(separator: ",")
        let gateways = path.gateways.map { "\($0)" }.joined(separator: ",")
        return "\(path.status)|\(interfaces)|\(gateways)"
    }

    static func describe(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "no network" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "ethernet" }
        return path.availableInterfaces.first?.name ?? "other"
    }
}
