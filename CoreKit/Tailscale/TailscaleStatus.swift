import Foundation

public struct TailscaleDevice: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var dnsName: String?
    public var addresses: [String]
    public var online: Bool
    /// A successful TCP connection is only a candidate, not proof of SFTP support.
    public var sshReachable: Bool?

    public var host: String? { dnsName ?? addresses.first }
}

public struct TailscaleSnapshot: Equatable, Sendable {
    public let backendState: String
    public let selfID: String?
    public var devices: [TailscaleDevice]
    /// False for disconnected, partial, or unrecognized status responses.
    public let canReconcileRemovals: Bool

    public var isRunning: Bool { backendState == "Running" }

    public static func decode(_ data: Data) throws -> Self {
        let status = try JSONDecoder().decode(Status.self, from: data)
        let selfID = status.local?.id
        var seen = Set<String>()
        var duplicates = Set<String>()
        var complete = status.peers != nil && selfID != nil && status.local?.online == true
        var devices: [TailscaleDevice] = []
        for entry in status.peers?.values ?? [:].values {
            guard let peer = entry.peer, let id = peer.id else {
                complete = false
                continue
            }
            guard id != selfID else { continue }
            guard seen.insert(id).inserted else {
                // Never infer deletion from a response with ambiguous identities.
                complete = false
                duplicates.insert(id)
                continue
            }
            let dns = peer.dnsName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let dnsName = dns.flatMap { $0.isEmpty ? nil : $0 }
            let addresses = (peer.addresses ?? []).filter { !$0.isEmpty }
            let name =
                peer.name.flatMap { $0.isEmpty ? nil : $0 }
                ?? dnsName?.components(separatedBy: ".").first ?? id
            devices.append(
                TailscaleDevice(
                    id: id, name: name, dnsName: dnsName, addresses: addresses,
                    online: peer.online ?? false
                ))
        }
        return Self(
            backendState: status.backendState,
            selfID: selfID,
            devices: devices.filter { !duplicates.contains($0.id) }.sorted { $0.id < $1.id },
            canReconcileRemovals: status.backendState == "Running" && complete
        )
    }
}

private struct Status: Decodable {
    let backendState: String
    let local: Peer?
    let peers: [String: PeerEntry]?

    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState"
        case local = "Self"
        case peers = "Peer"
    }
}

private struct Peer: Decodable {
    let id: String?
    let name: String?
    let dnsName: String?
    let addresses: [String]?
    let online: Bool?

    enum CodingKeys: String, CodingKey {
        case id = "ID"
        case name = "HostName"
        case dnsName = "DNSName"
        case addresses = "TailscaleIPs"
        case online = "Online"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try values.decodeIfPresent(String.self, forKey: .id)
        id = rawID.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        name = try values.decodeIfPresent(String.self, forKey: .name)
        dnsName = try values.decodeIfPresent(String.self, forKey: .dnsName)
        addresses = try values.decodeIfPresent([String].self, forKey: .addresses)
        online = try values.decodeIfPresent(Bool.self, forKey: .online)
    }
}

/// One malformed peer must not hide every other device, or cause removals.
private struct PeerEntry: Decodable {
    let peer: Peer?
    init(from decoder: any Decoder) throws {
        peer = try? Peer(from: decoder)
    }
}
