import AppKit
import ArgumentParser
import Foundation
import KktcliCore

struct SendImageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send-image",
        abstract: "Send one image to one chat (on by default, preview first)",
        discussion: """
            kktcli send-image <chat> <image> [--preview]
            kktcli send-image --chat-id <chat-id> <image> [--preview]

            Sending is on by default. 'kktcli config set send off' disables it (exit status 9).
            --preview always works and shows the room, its last messages and the file. Pasting
            needs KakaoTalk in front, so it is brought to the front only for the paste; the
            clipboard is saved before the image is put on it and restored afterwards, and the app
            that was in front before is brought back.
            """
    )

    @OptionGroup var options: AttachmentOptions
    func run() throws { try options.run(asImage: true) }
}

struct SendFileCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send-file",
        abstract: "Send one local file to one chat (on by default, preview first)",
        discussion: """
            kktcli send-file --chat-id <chat-id> <path> --preview
            kktcli send-file <chat> <path> --preview

            Without --preview, KakaoTalk comes to the front to paste the file.
            Only a new confirmation sheet showing the file name can be approved.
            Check the room before retrying any uncertain result.
            """
    )

    @OptionGroup var options: AttachmentOptions
    func run() throws { try options.run(asImage: false) }
}

struct AttachmentOptions: ParsableArguments {
    @Option(name: .long, help: "Send using a chat_id from 'kktcli chats'")
    var chatID: String?

    @Argument(help: "Chat name, or the file path when --chat-id is used")
    var firstValue: String

    @Argument(help: "Path to the file when a chat name is given")
    var secondValue: String?

    @Flag(name: .long, help: "Send nothing; show who it goes to and the file")
    var preview: Bool = false

    @Flag(name: .long, help: "Print one JSON document")
    var json: Bool = false

    @Flag(name: [.short, .long], help: "Keep the chat window open if kktcli opened it")
    var keepWindow: Bool = false

    @Option(name: .long, help: "While KakaoTalk is in front, press nothing until the keyboard and mouse were idle this many seconds")
    var idleSeconds: Double = UserActivityPolicy.defaultIdleSeconds

    @Option(name: .long, help: "Wait at most this many seconds for that (0 fails at once with KAKAOTALK_IN_USE)")
    var waitForIdle: Double = UserActivityPolicy.defaultWaitSeconds

    @Flag(name: .long, help: "Allow reopening a hidden main window (brings KakaoTalk to the front)")
    var allowActivate: Bool = false

    @Flag(name: .long, help: "Show AX traversal and retry details")
    var traceAX: Bool = false

    private var filePath: String { (chatID == nil ? secondValue : firstValue) ?? "" }

    func validate() throws {
        if chatID != nil, secondValue != nil {
            throw ValidationError("A chat name cannot be given together with --chat-id.")
        }
        guard !(chatID ?? firstValue).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !filePath.isEmpty else {
            throw ValidationError("A chat and a file path are required.")
        }
        for value in [idleSeconds, waitForIdle] where !(0...UserActivityPolicy.maximumSeconds).contains(value) {
            throw ValidationError("Invalid idle or wait time.")
        }
    }

    func run(asImage: Bool) throws {
        let report = withStdoutRedirectedToStderr(json) { () -> SendReport in
            if !preview {
                do {
                    try ConfigStore.requireSendEnabled()
                } catch let failure as ReadFailure {
                    return SendOutput.failureReport(failure, mode: "send")
                } catch {
                    return SendOutput.failureReport(ReadFailure(code: "SEND_FAILED", message: "\(error)"), mode: "send")
                }
            }
            return perform(asImage: asImage)
        }
        SendOutput.print(report, json: json)
        if let code = SendOutput.exitCode(report) {
            throw ExitCode(code)
        }
    }

    private func perform(asImage: Bool) -> SendReport {
        var report = SendReport(mode: preview ? "preview" : "send")
        let url = URL(fileURLWithPath: (filePath as NSString).expandingTildeInPath)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .fileSizeKey]),
              values.isRegularFile == true, values.isReadable == true, let bytes = values.fileSize, bytes > 0 else {
            report.error = .init(code: "INVALID_ARGUMENT", message: "Expected a readable, non-empty file at \(url.path)", hint: nil)
            report.details["exit_status"] = String(KktcliExitStatus.usage)
            return report
        }
        let image = asImage ? NSImage(contentsOf: url) : nil
        if asImage && image == nil {
            report.error = .init(code: "INVALID_ARGUMENT", message: "Not a readable image: \(url.path)", hint: nil)
            report.details["exit_status"] = String(KktcliExitStatus.usage)
            return report
        }
        let size = Int64(bytes)
        let fileLabel = "\(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))"
        report.file = fileLabel

        var session: RoomSession?
        var opened: RoomSession.Opened?
        do {
            let room = try RoomSession(traceAX: traceAX, idleSeconds: idleSeconds, waitForIdle: waitForIdle, allowActivate: allowActivate)
            session = room
            let located = try chatID.map { try room.locate(chatID: $0) } ?? room.locate(name: firstValue)
            let window = try room.open(located)
            opened = window
            let tail = room.tail(of: window.window, limit: 3, justOpened: window.openedByUs)
            let method = "chat_list_menu + paste (KakaoTalk brought to the front for it) + sheet 전송"
            let summary = SendPreview(
                title: located.row.title,
                memberCount: located.row.summary.memberCount,
                chatID: located.chatID,
                listPreview: located.row.summary.preview,
                listTime: located.row.summary.timeLabel,
                lastMessages: tail.suffix(3).map(SendContextMessage.init(item:)),
                sameNameRows: located.sameNameRows,
                text: (asImage ? "[이미지] " : "[파일] ") + fileLabel,
                method: method
            )
            report.preview = summary
            report.method = method
            if preview {
                report.ok = true
                report.window = room.close(window, keep: keepWindow)
                return report
            }

            try room.requireOnThisDesktop(window)
            guard room.stillShows(window) else {
                throw MessageSender.failure("SEND_TARGET_CHANGED", "The chat window closed or changed; nothing was sent.")
            }
            let now = try room.requireSendBaseline(window)
            let verified = try AttachmentPaster(session: room).paste(url, image: image, into: window, tailBefore: now)
            report.ok = true
            report.sent = true
            report.bubbleVerified = verified
            report.window = room.close(window, keep: keepWindow)
            return report
        } catch let failure as ReadFailure {
            if let session, let opened {
                report.window = session.close(opened, keep: keepWindow)
            }
            report.error = .init(code: failure.code, message: failure.message, hint: failure.hint)
            report.details = failure.details
            report.details["exit_status"] = String(failure.exitCode)
            return report
        } catch {
            report.error = .init(code: "SEND_FAILED", message: "\(error)", hint: nil)
            return report
        }
    }
}

/// Pastes an attachment into an open chat window and presses the confirmation sheet's 전송. The
/// clipboard is saved first and restored afterwards; KakaoTalk is brought to the front only for
/// the paste (Cmd-V goes through `KakaoTalkInputGuard`), then the previous app comes back.
struct AttachmentPaster {
    let session: RoomSession

    func paste(_ url: URL, image: NSImage?, into opened: RoomSession.Opened, tailBefore: SendVerification.Tail) throws -> Bool {
        let runner = session.runner
        let input = try session.emptyInput(in: opened)
        guard sheets(in: opened.window)?.isEmpty == true else {
            throw MessageSender.failure("SEND_TARGET_UNCERTAIN", "Cannot confirm that the room has no open sheet. Nothing was pasted.")
        }
        let pasteboard = NSPasteboard.general
        let originalChange = pasteboard.changeCount
        guard let saved = Self.save(pasteboard), pasteboard.changeCount == originalChange else {
            throw MessageSender.failure("SEND_CLIPBOARD_UNAVAILABLE", "The clipboard changed or could not be saved. Nothing was pasted.")
        }
        var ownedChange: Int?
        let previous = KakaoTalkInputGuard.shared.currentEvidence().focusedApplicationPID
            .flatMap { NSRunningApplication(processIdentifier: $0) }
        defer {
            if let ownedChange, pasteboard.changeCount == ownedChange {
                Self.restore(saved, to: pasteboard)
            }
            if let previous, previous.bundleIdentifier != KakaoTalkApp.bundleIdentifier {
                previous.activate(options: [])
            }
        }

        session.kakao.activate()
        _ = AXNodeReader.perform(opened.window.axElement, kAXRaiseAction)
        _ = AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let deadline = Date().addingTimeInterval(1.5)
        while !KakaoTalkInputGuard.shared.isKakaoTalkFrontmost(), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        try ConfigStore.requireSendEnabled()
        guard session.hasFocusedInput(input, in: opened), pasteboard.changeCount == originalChange else {
            throw MessageSender.failure("SEND_TARGET_CHANGED", "Focus or the clipboard changed. Nothing was pasted.")
        }
        ownedChange = pasteboard.clearContents()
        let object: NSPasteboardWriting
        if let image { object = image } else { object = url as NSURL }
        guard pasteboard.writeObjects([object]) else {
            throw MessageSender.failure("SEND_CLIPBOARD_UNAVAILABLE", "Could not put the attachment on the clipboard. Nothing was pasted.")
        }
        ownedChange = pasteboard.changeCount
        guard sheets(in: opened.window)?.isEmpty == true, session.hasFocusedInput(input, in: opened),
              AXNodeReader.read(input).snapshot.value == "", pasteboard.changeCount == ownedChange,
              runner.pressPaste() else {
            throw MessageSender.failure("SEND_TARGET_CHANGED", "Cannot verify the chat input or clipboard. Nothing was pasted.")
        }

        if let sheet = waitForSheet(in: opened.window) {
            if image == nil {
                let names = AXNodeReader.flatten(sheet, maxDepth: 10, budget: 200)
                guard names.contains(where: { [$0.title, $0.value, $0.desc].contains(url.lastPathComponent) }) else {
                    throw MessageSender.failure("SEND_TARGET_UNCERTAIN", "The sheet did not show the expected file name. No button was pressed.")
                }
            }
            guard let button = AXNodeReader.firstDescendant(of: sheet, maxNodes: 200, where: {
                SendButtonSafety.isSendButton(role: $0.snapshot.role, title: $0.snapshot.title, description: $0.snapshot.desc)
            })?.element else {
                throw MessageSender.failure("SEND_BUTTON_UNAVAILABLE", "The attachment sheet has no 전송 button. Check the room before retrying.")
            }
            let node = AXNodeReader.read(button).snapshot
            guard session.stillShows(opened), let current = sheets(in: opened.window), current.count == 1,
                  CFEqual(current[0], sheet), pasteboard.changeCount == ownedChange,
                  SendButtonSafety.isSendButton(role: node.role, title: node.title, description: node.desc),
                  AXNodeReader.boolAttribute(button, kAXEnabledAttribute) == true, ConfigStore.load().send else {
                throw MessageSender.failure("SEND_UNVERIFIED", "The room, clipboard or attachment sheet changed. Check the room before retrying.", details: ["probably_sent": "unknown"])
            }
            let status = AXNodeReader.perform(button, kAXPressAction)
            runner.log("attachment: pressed the sheet's 전송 status=\(status.rawValue)")
        } else {
            runner.log("attachment: no confirmation sheet appeared after the paste")
        }

        let verifyDeadline = Date().addingTimeInterval(image == nil ? 10.0 : 4.0)
        repeat {
            Thread.sleep(forTimeInterval: 0.3)
            guard let now = session.verificationTail(opened) else { continue }
            if image == nil {
                if SendVerification.fileSent(name: url.lastPathComponent, before: tailBefore, after: now) { return true }
            } else if SendVerification.imageSent(before: tailBefore, after: now) { return true }
        } while Date() < verifyDeadline
        throw MessageSender.failure(
            "SEND_UNVERIFIED",
            "No new outgoing attachment bubble was found. Check the room before doing anything else, and do not send it again.",
            details: ["probably_sent": "unknown"]
        )
    }

    private func sheets(in window: UIElement) -> [AXUIElement]? {
        guard let children = AXNodeReader.attribute(window.axElement, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        var result: [AXUIElement] = []
        for child in children {
            guard let role = AXNodeReader.attribute(child, kAXRoleAttribute) as? String else { return nil }
            if role == "AXSheet" { result.append(child) }
        }
        return result
    }

    private func waitForSheet(in window: UIElement) -> AXUIElement? {
        let deadline = Date().addingTimeInterval(2.0)
        repeat {
            if let current = sheets(in: window), current.count == 1 {
                return current[0]
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        return nil
    }

    /// Every item and type on the pasteboard, as data.
    static func save(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]]? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        for item in items {
            var types: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                types[type] = data
            }
            saved.append(types)
        }
        return saved
    }

    static func restore(_ saved: [[NSPasteboard.PasteboardType: Data]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let items = saved.map { types -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }
}
