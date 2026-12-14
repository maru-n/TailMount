import Common
import Combine
import CoreKit
import SwiftData
import SwiftUI

private let logger = Logger(category: "OpensRequestedWindows")

struct OpensRequestedWindows: ViewModifier {
    private static let notification = Notification.Name(
        "app.tailmount.TailMount.openWindowRequested"
    )

    @Environment(\.openWindow) private var openWindow
    @Environment(ConnectionsNavigation.self) private var navigation

    static func request(id: String) {
        NotificationCenter.default.post(name: notification, object: id)
    }

    func body(content: Content) -> some View {
        content.onReceive(
            NotificationCenter.default.publisher(for: Self.notification)
        ) { notification in
            guard let id = notification.object as? String else { return }
            openWindow.inFront(id: id)
            logger.notice("Opened window: \(id)")
        }
        .onReceive(NotificationCenter.default.publisher(for: AppDB.authenticationRequired).receive(on: RunLoop.main)) { notification in
            guard let id = notification.object as? UUID else { return }
            navigation.selectedConfig = try? SSHadowApp.modelContainer.mainContext.fetch(
                FetchDescriptor<ConnectionConfigModel>(predicate: #Predicate { $0.id == id })
            ).first
            openWindow.inFront(id: "connections")
            logger.notice("Opened authentication settings for device: \(id)")
        }
    }
}
