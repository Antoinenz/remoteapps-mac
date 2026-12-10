import Foundation
import Network

/// Network state for diagnostics: quick synchronous checks with short timeouts. No dialogs, no settings changed.
///
/// When a connection fails, the first question is whether the Mac is offline or the Windows PC
/// doesn't answer. They are fixed in different ways, so the report lists them separately.
enum NetworkState {
    /// Whether a network path is available, and whether it is Wi-Fi or wired.
    static func summary() -> String {
        let monitor = NWPathMonitor()
        let semaphore = DispatchSemaphore(value: 0)
        var result = "unknown"
        monitor.pathUpdateHandler = { path in
            if path.status == .satisfied {
                let kinds = [
                    path.usesInterfaceType(.wifi) ? "wifi" : nil,
                    path.usesInterfaceType(.wiredEthernet) ? "ethernet" : nil,
                    path.usesInterfaceType(.cellular) ? "cellular" : nil,
                    path.usesInterfaceType(.other) ? "other" : nil,
                ].compactMap { $0 }
                let expensive = path.isExpensive ? " (metered)" : ""
                result = "online via \(kinds.isEmpty ? "unknown" : kinds.joined(separator: "+"))\(expensive)"
            } else {
                result = "offline"
            }
            semaphore.signal()
        }
        monitor.start(queue: .global(qos: .utility))
        // The path state is usually immediate, but the report must not hang waiting for it.
        _ = semaphore.wait(timeout: .now() + 2)
        monitor.cancel()
        return result
    }

    /// Whether port 3389 on the PC answers, with the handshake time.
    static func reachability(host: String) -> String {
        let start = Date()
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: 3389) ?? 3389,
                                      using: .tcp)
        let semaphore = DispatchSemaphore(value: 0)
        var result = "no answer within 4 s"
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                result = "port 3389 reachable (\(ms) ms)"
                semaphore.signal()
            case .failed(let error):
                result = "port 3389 failed: \(error.localizedDescription)"
                semaphore.signal()
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .utility))
        _ = semaphore.wait(timeout: .now() + 4)
        connection.cancel()
        return result
    }
}
