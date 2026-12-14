import Foundation
import SwiftData

public struct EventFilter: Hashable {
    public var hiddenLevels: Set<Event.Level> = []
    public var hiddenCategories: Set<Event.Category> = []

    public init() {}

    public func descriptor(matching search: String) -> FetchDescriptor<EventModel> {
        let hiddenLevels = hiddenLevels.map(\.rawValue)
        let hiddenCategories = hiddenCategories.map(\.rawValue)
        let search = search.trimmingCharacters(in: .whitespaces)
        let visible = #Predicate<EventModel> { event in
            !hiddenLevels.contains(event.level)
                && !hiddenCategories.contains(event.category)
        }
        // Keep each macro expansion small enough for Swift 6.3 to type-check.
        let matches = #Predicate<EventModel> { event in
            event.message.localizedStandardContains(search)
                || event.detail?.localizedStandardContains(search) == true
                || event.sourceName?.localizedStandardContains(search) == true
        }
        let predicate =
            search.isEmpty
            ? visible
            : #Predicate<EventModel> { event in
                visible.evaluate(event) && matches.evaluate(event)
            }
        return FetchDescriptor(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
    }
}
