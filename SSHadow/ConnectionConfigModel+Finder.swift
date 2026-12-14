import Common
import CoreKit
import FileProvider

private let logger = Logger(category: "ConnectionConfigModel+Finder")

extension ConnectionConfigModel {
    func resolveFolderUrl() async -> URL? {
        guard isEnabled() else { return nil }
        do {
            return try await TailMountCollection.domain.manager.getUserVisibleURL(
                for: NSFileProviderItemIdentifier(TailMountCollection.identifier(device: id))
            )
        } catch {
            logger.error("Failed to resolve URL for \(self): \(error)")
            return nil
        }
    }
}
