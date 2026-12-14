import FileProvider
import Foundation

/// One Finder location, with a stable namespace for each remote filesystem.
public enum TailMountCollection {
    public static let id = UUID(uuidString: "98C77371-27AB-4D6F-B054-B918CD89215F")!
    public static var domain: NSFileProviderDomain {
        let domain = NSFileProviderDomain(id: id, displayName: "TailMount")
        domain.supportsSyncingTrash = false
        return domain
    }

    public static func identifier(device: UUID, item: String = NSFileProviderItemIdentifier.rootContainer.rawValue) -> String {
        let prefix = "device/\(device.uuidString)"
        return item == NSFileProviderItemIdentifier.rootContainer.rawValue ? prefix : "\(prefix)/\(item)"
    }

    public static func parse(_ identifier: String) -> (device: UUID, item: String)? {
        let parts = identifier.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "device", let id = UUID(uuidString: String(parts[1])) else { return nil }
        let item = parts.count == 2 ? NSFileProviderItemIdentifier.rootContainer.rawValue : String(parts[2])
        guard !item.isEmpty else { return nil }
        return (id, item)
    }

    public static func deviceRoot(containing item: NSFileProviderItemIdentifier) -> NSFileProviderItemIdentifier? {
        parse(item.rawValue).map { NSFileProviderItemIdentifier(identifier(device: $0.device)) }
    }

    public static func isDeviceRoot(_ identifier: String) -> Bool {
        parse(identifier)?.item == NSFileProviderItemIdentifier.rootContainer.rawValue
    }
}

public struct CollectionDevice: Message, Identifiable {
    public let id: UUID
    public let name: String
    public let enabled: Bool

    public init(id: UUID, name: String, enabled: Bool) {
        self.id = id
        self.name = name
        self.enabled = enabled
    }

    public var item: Item {
        Item(id: TailMountCollection.identifier(device: id), parentId: NSFileProviderItemIdentifier.rootContainer.rawValue,
             name: name, kind: .folder, size: nil, flags: [.readable, .writable, .executable],
             accessTime: nil, modifyTime: nil, createTime: nil, revision: 0, enumeratedAt: nil)
    }
}
