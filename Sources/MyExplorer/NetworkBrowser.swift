// SPDX-License-Identifier: Apache-2.0
import Foundation
import Network
import ExplorerCore

/// Looks for file servers on the local network with Bonjour while the tree's Network group is
/// open. Each service found is resolved (host, port, TXT) before it is shown. macOS asks for the
/// Local Network permission the first time this starts.
@MainActor
final class NetworkBrowser: NSObject, @preconcurrency NetServiceDelegate {
    enum State: Equatable { case searching, ready, denied }

    /// Smoke test only: no real browsing (the permission would be asked of the test build).
    static var disabledForSmoke = false

    var onChange: ((NetworkDiscovery, State) -> Void)?
    private(set) var discovery = NetworkDiscovery()
    private(set) var state: State = .searching
    private var browsers: [NWBrowser] = []
    private var resolving: [NetService] = []
    private var services: [ObjectIdentifier: NetworkDiscovery.Service] = [:]

    var isRunning: Bool { !browsers.isEmpty }

    func start() {
        guard browsers.isEmpty, !Self.disabledForSmoke else { return }
        state = .searching
        discovery = NetworkDiscovery()
        report()
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        for service in NetworkDiscovery.Service.allCases {
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: service.rawValue, domain: "local."), using: parameters)
            browser.stateUpdateHandler = { [weak self] update in
                MainActor.assumeIsolated { self?.browserState(update) }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                MainActor.assumeIsolated { self?.found(results, service: service) }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    func stop() {
        browsers.forEach { $0.cancel() }
        browsers.removeAll()
        resolving.forEach { $0.stop(); $0.delegate = nil }
        resolving.removeAll()
        services.removeAll()
    }

    private func browserState(_ update: NWBrowser.State) {
        switch update {
        case .ready:
            if state == .searching { state = .ready; report() }
        case .waiting(let error), .failed(let error):
            // The Local Network permission refused shows as a DNS policy error.
            if case .dns(let code) = error, code == Int32(kDNSServiceErr_PolicyDenied) { state = .denied; report() }
        default: break
        }
    }

    private func found(_ results: Set<NWBrowser.Result>, service: NetworkDiscovery.Service) {
        var names = Set<String>()
        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
            names.insert(name)
            guard !discovery.servers.contains(where: { $0.name == name && $0.services.contains(service) }),
                  !resolving.contains(where: { $0.name == name && $0.type == type }) else { continue }
            let resolver = NetService(domain: domain, type: type, name: name)
            resolver.delegate = self
            services[ObjectIdentifier(resolver)] = service
            resolving.append(resolver)
            resolver.resolve(withTimeout: 5)
        }
        // Gone: what this browser no longer sees.
        for server in discovery.servers where server.services.contains(service) && !names.contains(server.name) {
            discovery.remove(name: server.name, service: service)
        }
        state = .ready
        report()
    }

    // Delivered on the main run loop, where the resolvers are scheduled.
    func netServiceDidResolveAddress(_ sender: NetService) { resolved(sender) }
    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) { finish(sender) }

    private func resolved(_ resolver: NetService) {
        defer { finish(resolver) }
        guard let service = services[ObjectIdentifier(resolver)], let host = resolver.hostName else { return }
        let record = resolver.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        func text(_ key: String) -> String? { record[key].flatMap { String(data: $0, encoding: .utf8) } }
        discovery.add(.init(name: resolver.name, service: service, host: host, port: resolver.port > 0 ? resolver.port : nil,
                            path: text("path"), model: text("model")))
        report()
    }

    private func finish(_ resolver: NetService) {
        resolver.stop(); resolver.delegate = nil
        services.removeValue(forKey: ObjectIdentifier(resolver))
        resolving.removeAll { $0 === resolver }
    }

    private func report() { onChange?(discovery, state) }
}
