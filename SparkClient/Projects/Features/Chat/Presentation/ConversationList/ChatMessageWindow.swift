import Combine
import Foundation

/// One contiguous, bounded slice of the local conversation. A cursor is
/// always derived from a persisted row, never from an optimistic echo.
struct ChatMessageWindow: Equatable {
    static let initialNewestLimit = 24
    static let pageSize = 32
    static let capacity = 160
    static let warmThreads = 3

    enum Direction { case earlier, later }
    private(set) var rows: [ChatMessage] = []
    var hasEarlier = false
    var hasLater = false
    var loading = false
    fileprivate(set) var revision: UInt64 = 0
    var scrollRequest: UInt64 = 0

    static func precedes(_ a: ChatMessage, _ b: ChatMessage) -> Bool {
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.clientMessageID.uuidString < b.clientMessageID.uuidString
    }

    mutating func replace(_ page: [ChatMessage], earlier: Bool, later: Bool = false) {
        hasEarlier = earlier || page.count > Self.capacity
        hasLater = later
        rows = Array(page.suffix(Self.capacity))
    }

    mutating func apply(
        _ incoming: [ChatMessage], removed: Set<UUID> = [],
        direction: Direction? = nil, hasMore: Bool = false, retainViewport: Bool = false
    ) {
        var byID = Dictionary(rows.map { ($0.clientMessageID, $0) }, uniquingKeysWith: { _, last in last })
        for id in removed { byID[id] = nil }
        for row in incoming {
            if direction == nil, byID[row.clientMessageID] == nil {
                if let first = rows.first, Self.precedes(row, first), hasEarlier || retainViewport {
                    hasEarlier = true
                    continue
                }
                if hasLater, let last = rows.last, Self.precedes(last, row) { continue }
            }
            byID[row.clientMessageID] = row
        }
        if direction == .earlier { hasEarlier = hasMore }
        if direction == .later { hasLater = hasMore }
        let ordered = byID.values.sorted { Self.precedes($0, $1) }
        if ordered.count <= Self.capacity {
            rows = ordered
        } else if direction == .earlier || (direction == nil && retainViewport) {
            rows = Array(ordered.prefix(Self.capacity))
            hasLater = true
        } else {
            rows = Array(ordered.suffix(Self.capacity))
            hasEarlier = true
        }
    }

    mutating func remove(_ clientID: UUID) {
        rows.removeAll { $0.clientMessageID == clientID }
    }
}

/// Timeline notifications never invalidate the outer composer or navigation tree.
@MainActor
final class ChatTimelineStore: ObservableObject {
    @Published private(set) var windows: [UUID: ChatMessageWindow] = [:]
    private var recent: [UUID] = []
    private var reviewing: Set<UUID> = []

    subscript(id: UUID) -> ChatMessageWindow { windows[id] ?? ChatMessageWindow() }

    func mutate(_ id: UUID, _ body: (inout ChatMessageWindow) -> Void) {
        var next = self[id]
        body(&next)
        if next.rows != self[id].rows {
            next.revision &+= 1
        } else if next == windows[id] {
            return
        }
        windows[id] = next
    }

    func setReviewing(_ id: UUID, _ value: Bool) {
        if value { reviewing.insert(id) } else { reviewing.remove(id) }
    }

    func isReviewing(_ id: UUID) -> Bool { reviewing.contains(id) || self[id].hasLater }

    func open(_ id: UUID, generating: Set<UUID>) {
        recent.removeAll { $0 == id }
        recent = Array((recent + [id]).suffix(ChatMessageWindow.warmThreads))
        reviewing.remove(id)
        for other in Array(windows.keys) where other != id && !generating.contains(other) {
            let window = self[other]
            if !recent.contains(other) || window.hasLater {
                remove(other)
            } else if window.rows.count > ChatMessageWindow.initialNewestLimit {
                mutate(other) { $0.replace(Array(window.rows.suffix(ChatMessageWindow.initialNewestLimit)), earlier: true) }
            }
        }
    }

    func remove(_ id: UUID) {
        windows[id] = nil
        recent.removeAll { $0 == id }
        reviewing.remove(id)
    }

    func reset() {
        windows.removeAll()
        recent.removeAll()
        reviewing.removeAll()
    }
}
