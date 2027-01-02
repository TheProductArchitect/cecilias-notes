import Foundation

/// One-shot click Y within a text block — consumed when the editor attaches.
@MainActor
enum MacPendingTextCursor {
    private static var clickYByElementId: [UUID: CGFloat] = [:]

    static func set(elementId: UUID, clickYInBlock: CGFloat) {
        clickYByElementId[elementId] = clickYInBlock
    }

    private static var caretByElementId: [UUID: Int] = [:]

    static func set(elementId: UUID, caret: Int) { caretByElementId[elementId] = caret }
    static func takeCaret(elementId: UUID) -> Int? { caretByElementId.removeValue(forKey: elementId) }

    static func take(elementId: UUID) -> CGFloat? {
        clickYByElementId.removeValue(forKey: elementId)
    }
}
