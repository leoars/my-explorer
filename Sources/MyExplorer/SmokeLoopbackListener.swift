// SPDX-License-Identifier: Apache-2.0
import Foundation
import Network

/// For the smoke tests only: a port on this Mac's loopback that counts who connects to it, to
/// show that a preview asked the network for nothing. It answers nobody.
final class SmokeLoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var count = 0
    private var ready = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.lock(); self.count += 1; self.lock.unlock()
            connection.cancel()
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            self.lock.lock(); self.ready = true; self.lock.unlock()
        }
        listener.start(queue: .global(qos: .userInitiated))
    }

    var connections: Int { lock.lock(); defer { lock.unlock() }; return count }
    var port: UInt16? { lock.lock(); defer { lock.unlock() }; return ready ? listener.port?.rawValue : nil }
    func stop() { listener.cancel() }
}
