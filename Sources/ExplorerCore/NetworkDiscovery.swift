// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Servers on the local network, as Bonjour announces them: one entry per server name, with
/// the file services it offers. Pure: the app feeds it the browsers' results.
public struct NetworkDiscovery: Equatable, Sendable {
    /// The Bonjour services for file sharing, most preferred first when connecting.
    public enum Service: String, CaseIterable, Sendable {
        case smb = "_smb._tcp"
        case nfs = "_nfs._tcp"
        case webdavSecure = "_webdavs._tcp"
        case webdav = "_webdav._tcp"
        case ftp = "_ftp._tcp"

        var scheme: String {
            switch self {
            case .smb: "smb"
            case .nfs: "nfs"
            case .webdavSecure: "https"
            case .webdav: "http"
            case .ftp: "ftp"
            }
        }
    }

    /// One announcement: a service of a server, at a host name and port.
    public struct Announcement: Hashable, Sendable {
        public let name: String
        public let service: Service
        public let host: String
        public let port: Int?
        /// From the TXT record: "path" (WebDAV), "model" (the kind of device).
        public let path: String?
        public let model: String?
        public init(name: String, service: Service, host: String, port: Int? = nil, path: String? = nil, model: String? = nil) {
            self.name = name; self.service = service; self.host = host; self.port = port; self.path = path; self.model = model
        }
    }

    public struct Server: Equatable, Sendable {
        public let name: String
        public let services: [Service]
        public let model: String?
        /// The address to connect with each service, in the order of preference.
        public let addresses: [(service: Service, url: URL)]
        public var preferred: URL? { addresses.first?.url }
        public static func == (lhs: Server, rhs: Server) -> Bool {
            lhs.name == rhs.name && lhs.services == rhs.services && lhs.model == rhs.model && lhs.addresses.map(\.url) == rhs.addresses.map(\.url)
        }
    }

    private var announcements: Set<Announcement> = []
    public init() {}

    public mutating func add(_ announcement: Announcement) { announcements.insert(announcement) }
    /// A server stopped announcing a service.
    public mutating func remove(name: String, service: Service) {
        announcements = announcements.filter { !($0.name == name && $0.service == service) }
    }
    /// What one browser sees now, replacing what it saw before (NWBrowser reports whole sets).
    public mutating func replace(_ service: Service, with seen: [Announcement]) {
        announcements = announcements.filter { $0.service != service }.union(seen.filter { $0.service == service })
    }

    /// The servers, by name, each with its services in the order of preference.
    public var servers: [Server] {
        let byName = Dictionary(grouping: announcements, by: \.name)
        return byName.map { name, offers in
            let ordered = offers.sorted { Service.allCases.firstIndex(of: $0.service)! < Service.allCases.firstIndex(of: $1.service)! }
            let addresses = ordered.compactMap { offer in Self.url(for: offer).map { (offer.service, $0) } }
            return Server(name: name, services: ordered.map(\.service), model: offers.compactMap(\.model).first, addresses: addresses)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The Connect to Server address for an announcement; nil when it would not be accepted.
    static func url(for offer: Announcement) -> URL? {
        var host = offer.host
        if host.hasSuffix(".") { host.removeLast() }
        let defaultPort: Int? = switch offer.service {
        case .smb: 445
        case .nfs: 2049
        case .webdavSecure: 443
        case .webdav: 80
        case .ftp: 21
        }
        let port = offer.port.flatMap { $0 == defaultPort ? nil : $0 }.map { ":\($0)" } ?? ""
        var path = ""
        if offer.service == .webdav || offer.service == .webdavSecure, let given = offer.path, !given.isEmpty {
            path = given.hasPrefix("/") ? given : "/" + given
        }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        return ServerAddress.parse("\(offer.service.scheme)://\(bracketed)\(port)\(path)")?.url
    }
}
