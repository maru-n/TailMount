import Common
import FileProvider
import UniformTypeIdentifiers

private let logger = Logger(category: "FPItem")

public class FPItem: NSObject, NSFileProviderItem {
    private let item: Item

    public init(item: Item) {
        self.item = item
        super.init()
        logger.info("Init \(self.desc)")
    }

    public var itemIdentifier: NSFileProviderItemIdentifier {
        item.id
    }

    public var parentItemIdentifier: NSFileProviderItemIdentifier {
        item.parentId ?? .rootContainer
    }

    public var filename: String { item.name }

    public var contentType: UTType {
        switch item.kind {
        case .file:
            UTType(file: item.name)
        case .folder:
            .folder
        case .package:
            UTType(package: item.name)
        case .symlink(_):
            .symbolicLink
        }
    }

    public var capabilities: NSFileProviderItemCapabilities {
        if TailMountCollection.isDeviceRoot(item.rawId) {
            return [.allowsReading, .allowsWriting]
        }
        return [
            .allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting,
            .allowsDeleting,
        ]
    }

    public var contentPolicy: NSFileProviderContentPolicy {
        .downloadLazily
    }

    public var fileSystemFlags: NSFileProviderFileSystemFlags {
        NSFileProviderFileSystemFlags(from: item.flags ?? [])
    }

    public var documentSize: NSNumber? {
        item.size as? NSNumber
    }

    public var creationDate: Date? {
        item.createTime ?? item.modifyTime
    }

    public var contentModificationDate: Date? {
        item.modifyTime
    }

    public var lastUsedDate: Date? {
        item.accessTime
    }

    public var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(
            contentVersion: item.contentVersion,
            metadataVersion: item.metadataVersion
        )
    }

    public var symlinkTargetPath: String? {
        if case .symlink(let target) = item.kind { target } else { nil }
    }
}
