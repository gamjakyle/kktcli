import ApplicationServices.HIServices
import Foundation
import KktcliCore

/// Finds and opens one room the way `read` does, for `send`, `send-image` and their previews:
/// the user-activity guard, the main-window policy and the chat-list context menu
/// (채팅방 열기). No search typing, no Enter, no activation.
final class RoomSession {
    struct Located {
        let row: LocatedChatRow
        let access: ChatListAccess
        /// Other chat-list rows with the same normalized name.
        let sameNameRows: Int
        let chatID: String?
    }

    struct Opened {
        let window: UIElement
        let openedByUs: Bool
        let wasUntitled: Bool
        let title: String
    }

    let runner: AXActionRunner
    let kakao: KakaoTalkApp
    let locator: ChatListLocator
    let activity: UserActivityGuard
    let mainWindowAccess: MainWindowAccess

    /// Permission, main-window policy (before the login check) and login state.
    init(traceAX: Bool, idleSeconds: Double, waitForIdle: Double, allowActivate: Bool) throws {
        guard AccessibilityPermission.ensureGranted() else {
            AccessibilityPermission.printInstructions()
            throw ReadFailure(
                code: "ACCESSIBILITY_PERMISSION_DENIED",
                message: "Accessibility permission is not granted to kktcli.",
                hint: "Grant it in System Settings > Privacy & Security > Accessibility (손쉬운 사용)."
            )
        }
        let runner = AXActionRunner(traceEnabled: traceAX)
        let activity = UserActivityGuard(idleSeconds: idleSeconds, waitBudget: waitForIdle, runner: runner)
        let access = MainWindowAccess(runner: runner, activity: activity, allowActivate: allowActivate)
        // Before the login check, which would activate KakaoTalk when kAXWindows lists no main
        // window; skipped when the main window was found on another desktop (logged in).
        var earlyAction: ChatListLocator.MainWindowAction?
        if KakaoTalkApp.isRunning, let early = try? KakaoTalkApp(autoLaunch: false) {
            earlyAction = try access.resolve(locator: ChatListLocator(kakao: early, runner: runner), allowOpenCommand: false).action
        }
        let kakao: KakaoTalkApp
        do {
            kakao = earlyAction == .otherDesktop
                ? try KakaoTalkApp(autoLaunch: false)
                : try AuthBootstrap.requireAuthenticated(traceAX: traceAX)
        } catch {
            throw ReadFailure(code: "KAKAO_UNAVAILABLE", message: "\(error)")
        }
        self.runner = runner
        self.kakao = kakao
        self.activity = activity
        self.mainWindowAccess = access
        self.locator = ChatListLocator(kakao: kakao, runner: runner)
    }

    private func listAccess() throws -> ChatListAccess {
        let (mainWindow, _) = try locator.requireMainWindow(allowOpenCommand: false, access: mainWindowAccess)
        let verified = try locator.verifiedAccess(in: mainWindow, activity: activity)
        // A query left in the search field hides rooms, among them same-name rooms that make a
        // name or chat_id ambiguous: the full list is restored first, or nothing is done.
        if try ChatListRecoverer(kakao: kakao, runner: runner).clearLeftoverQuery(
            in: mainWindow,
            table: verified.access.table,
            tableVerified: verified.verified,
            activity: activity
        ) {
            return try locator.verifiedAccess(in: mainWindow, activity: activity).access
        }
        return verified.access
    }

    /// Rows whose normalized title is `normalizedName`, with their indices.
    private func sameNameRows(_ normalizedName: String, rows: [AXUIElement]) throws -> [LocatedChatRow] {
        var result: [LocatedChatRow] = []
        for index in rows.indices {
            try ReadInterruption.check("while scanning the chat list")
            guard let title = locator.title(of: rows[index]), ChatTextNormalizer.normalize(title) == normalizedName else { continue }
            result.append(locator.located(index, title: title, rows: rows))
        }
        return result
    }

    /// A chat_id must point at exactly one row (preview match or one-to-one elimination).
    func locate(chatID: String) throws -> Located {
        let registry = ChatIdentityRegistryStore.shared
        guard let record = registry.record(for: chatID) else {
            throw ReadFailure(code: "UNKNOWN_CHAT_ID", message: "Unknown chat_id '\(chatID)'.", hint: "Run 'kktcli chats' first.")
        }
        if record.isRetired {
            throw ChatListLocator.staleChatID(chatID, record: record)
        }
        let access = try listAccess()
        let rows = AXNodeReader.rows(of: access.table)
        let candidates = try sameNameRows(record.normalizedName, rows: rows)
        guard !candidates.isEmpty else {
            throw ReadFailure(code: "CHAT_NOT_IN_LIST", message: "No chat-list row is titled '\(record.displayName)'.", hint: "Run 'kktcli chats' to refresh chat_ids.")
        }
        switch registry.resolution(of: chatID, among: candidates.map(ChatListLocator.discovery)) {
        case .row(let position):
            registry.refresh(chatID: chatID, with: ChatListLocator.discovery(candidates[position]))
            return Located(row: candidates[position], access: access, sameNameRows: candidates.count - 1, chatID: chatID)
        case .stale:
            throw ChatListLocator.staleChatID(chatID, record: record)
        case .ambiguous:
            throw ChatListLocator.ambiguousChatID(chatID, record: record, candidates: candidates)
        case .notFound:
            throw ReadFailure(code: "CHAT_NOT_IN_LIST", message: "The room of chat_id '\(chatID)' is not in the chat list.", hint: "Run 'kktcli chats' to refresh chat_ids.")
        }
    }

    /// A name must match exactly one row (exact title, or the only row with that normalized
    /// name); several rooms with that name need a chat_id.
    func locate(name: String) throws -> Located {
        let access = try listAccess()
        let rows = AXNodeReader.rows(of: access.table)
        let wanted = ChatListLocator.trimmed(name)
        let candidates = try sameNameRows(ChatTextNormalizer.normalize(RoomTitle.expectedWindowTitle(forRowTitle: wanted)), rows: rows)
            + (try sameNameRows(ChatTextNormalizer.normalize(wanted), rows: rows))
        var unique: [LocatedChatRow] = []
        for row in candidates where !unique.contains(where: { $0.index == row.index }) {
            unique.append(row)
        }
        let exact = unique.filter { $0.title == wanted || RoomTitle.windowMatchesRow(windowTitle: wanted, rowTitle: $0.title) }
        guard unique.count <= 1 else {
            throw ReadFailure(
                code: "AMBIGUOUS_CHAT",
                message: "\(unique.count) chats are named like '\(name)'" + (exact.count == 1 ? " (one exactly)" : "") + "; nothing was sent.",
                hint: "Use --chat-id from 'kktcli chats' and check the room by its preview.",
                exitCode: KktcliExitStatus.ambiguousChatID,
                details: ["candidates": unique.map { "\($0.title) | \($0.summary.preview ?? "-") | \($0.summary.timeLabel ?? "-")" }.joined(separator: "\n")]
            )
        }
        guard let row = unique.first else {
            throw ReadFailure(code: "CHAT_NOT_IN_LIST", message: "No chat-list row is named '\(name)'.", hint: "Check the name with 'kktcli chats'.")
        }
        return Located(row: row, access: access, sameNameRows: 0, chatID: nil)
    }

    /// Opens the room through its context menu (waits for the user-activity guard). When
    /// other rooms share the name, an already open window cannot be told apart by its title,
    /// so the window must be one that appeared after the press.
    func open(_ located: Located) throws -> Opened {
        let opener = ChatRoomMenuOpener(kakao: kakao, runner: runner, activity: activity)
        let room = try opener.open(located.row, access: located.access, skipUnread: false)
        if !room.isNewWindow, located.sameNameRows > 0 {
            throw ReadFailure(
                code: "SEND_TARGET_UNCERTAIN",
                message: "A window titled '\(located.row.title)' was already open and \(located.sameNameRows) other room(s) share the name, so the right window cannot be confirmed; nothing was sent.",
                hint: "Close the open window(s) of that name and retry.",
                exitCode: KktcliExitStatus.sendUnverified
            )
        }
        let title = OpenedWindowRule.isUntitled(room.window.title)
            ? RoomTitle.expectedWindowTitle(forRowTitle: located.row.title)
            : (room.window.title ?? located.row.title)
        return Opened(window: room.window, openedByUs: room.isNewWindow, wasUntitled: room.windowTitleEmpty, title: title)
    }

    /// The newest `limit` messages of an open chat window (no scrollback).
    func tail(of window: UIElement, limit: Int, justOpened: Bool) -> [TranscriptItem] {
        let parts = justOpened
            ? StructuredTranscriptReader.waitForParts(in: window, timeout: 1.5)
            : StructuredTranscriptReader.parts(in: window)
        guard let parts else { return [] }
        return StructuredTranscriptReader(runner: runner).read(
            parts,
            options: TranscriptReadOptions(limit: limit, includeSystem: false, scrollback: false, scrollbackTimeout: 0)
        ).items
    }

    func emptyInput(in opened: Opened) throws -> AXUIElement {
        guard stillShows(opened), let input = AXNodeReader.firstDescendant(of: opened.window.axElement, maxNodes: 600, where: {
            $0.snapshot.role == AXRoleName.textArea && $0.snapshot.identifier == ChatListLocator.messageInputIdentifier
        }), let draft = input.snapshot.value else {
            throw MessageSender.failure("SEND_INPUT_UNAVAILABLE", "Cannot verify the room's message input. Nothing was sent.")
        }
        guard draft.isEmpty else {
            throw MessageSender.failure("SEND_INPUT_NOT_EMPTY", "The room already has a draft. Nothing was sent or changed.")
        }
        return input.element
    }

    /// Global keyboard events require the exact input, even when another chat is frontmost.
    func hasFocusedInput(_ input: AXUIElement, in opened: Opened) -> Bool {
        guard stillShows(opened), let window = kakao.applicationElement.focusedWindow,
              CFEqual(window.axElement, opened.window.axElement),
              let focused = kakao.applicationElement.focusedUIElement else { return false }
        return CFEqual(focused.axElement, input)
    }

    /// A missing transcript or a failed AX read is not evidence of an empty room.
    func verificationTail(_ opened: Opened) -> SendVerification.Tail? {
        guard stillShows(opened), let parts = StructuredTranscriptReader.parts(in: opened.window) else { return nil }
        let result = StructuredTranscriptReader(runner: runner).read(
            parts, options: TranscriptReadOptions(limit: 6, includeSystem: false, scrollback: false, scrollbackTimeout: 0)
        )
        guard !result.interrupted,
              AXNodeReader.count(parts.table, kAXRowsAttribute) == result.totalRows else { return nil }
        return .init(totalRows: result.totalRows, rowsRead: result.rowsRead, items: result.items, lastRow: result.lastRow)
    }

    func requireSendBaseline(_ opened: Opened) throws -> SendVerification.Tail {
        guard let tail = verificationTail(opened) else {
            throw MessageSender.failure("SEND_TARGET_UNCERTAIN", "Could not verify the room's transcript. Nothing was sent.")
        }
        return tail
    }

    /// Closes a window this command opened (its own close button; title not checked).
    @discardableResult
    func close(_ opened: Opened, keep: Bool) -> String {
        guard opened.openedByUs else { return "untouched" }
        guard !keep else { return "kept_open" }
        let outcome = ChatWindowCloser(kakao: kakao, runner: runner).close(opened.window, expectedTitle: nil)
        return outcome == .closed ? "closed" : "left_open (\(outcome.code))"
    }

    /// A real send only goes to a room window on the current desktop (listed in kAXWindows).
    /// A window that opened on another desktop (the main window is there) can be previewed but
    /// is not typed into or pressed: untested, so nothing is sent.
    func requireOnThisDesktop(_ opened: Opened) throws {
        guard kakao.windows.contains(where: { CFEqual($0.axElement, opened.window.axElement) }) else {
            throw ReadFailure(
                code: "SEND_TARGET_UNCERTAIN",
                message: "The room's window opened on another desktop or Space, where kktcli does not send; nothing was sent.",
                hint: "Show KakaoTalk on this desktop and retry.",
                exitCode: KktcliExitStatus.sendUnverified
            )
        }
    }

    /// The window is still there (same element) and shows the same room.
    func stillShows(_ opened: Opened) -> Bool {
        guard kakao.windows.contains(where: { CFEqual($0.axElement, opened.window.axElement) }) else { return false }
        let snapshot = AXNodeReader.read(opened.window.axElement).snapshot
        guard !snapshot.readFailed else { return false }
        if OpenedWindowRule.isUntitled(snapshot.title) { return opened.wasUntitled }
        return ChatListLocator.trimmed(snapshot.title) == ChatListLocator.trimmed(opened.title)
    }
}
