import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum InsertionMethod: String, CaseIterable, Identifiable {
    /// Clipboard paste with a lazily-provided item: fastest and works almost everywhere.
    case paste
    /// Synthesized Unicode keystrokes: never touches the clipboard; for apps that mangle pastes.
    case type

    var id: String { rawValue }

    var label: String {
        switch self {
        case .paste: "Paste (fastest)"
        case .type: "Type characters"
        }
    }
}

/// Inserts text into the focused app with no fixed sleeps on the critical path.
///
/// Paste mode puts a *promised* item on the clipboard and sends ⌘V straight away. The target app
/// pulls the text through `pasteboard(_:item:provideDataForType:)`, which tells us it has the text.
/// The user's clipboard goes back once the text shows up in the text box (see `watchLanding`): a
/// busy app may read the clipboard more than once, and its last read must still get the dictation.
@MainActor
final class TextInserter: NSObject, NSPasteboardItemDataProvider {
    static let shared = TextInserter()

    enum Outcome {
        case inserted
        /// No Accessibility access, so the text was left on the clipboard for the user to paste.
        case copiedOnly
    }

    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let pasteboard = NSPasteboard.general
    private var promisedText = ""
    private var savedItems: [NSPasteboardItem]?
    private var promiseChangeCount = 0
    private var restoreWork: DispatchWorkItem?
    /// The pending paste goes to a remote-desktop viewer (see `remoteDesktopApps`).
    private var pastingRemotely = false
    /// Its ⌘V, waiting for the viewer to copy the text across, and a Return to follow it.
    private var remotePaste: DispatchWorkItem?
    private var returnAfterRemotePaste = false
    private var remoteViewerRead = false
    /// `--scratch-test` only: deliver keystrokes to this process instead of the focused app.
    var testTargetPID: pid_t?
    /// Whether the app took the last paste (it reads the promised text when it really pastes):
    /// nil when that can't be told (typed text, a remote desktop, or your clipboard not restored).
    private(set) var pasteTaken: Bool?
    private var pasteCount = 0
    private var pasteSentAt: ContinuousClock.Instant?
    /// The app the pending paste went to, and the wait for the text to show up there.
    private var pasteTarget: pid_t?
    private var landingWatch: Task<Void, Never>?
    /// Called when the app reads the last paste's text, however late.
    var onPasteTaken: (() -> Void)?

    func insert(_ text: String, method: InsertionMethod, restoreClipboard: Bool) -> Outcome {
        guard Permissions.accessibilityGranted else {
            copy(text)
            return .copiedOnly
        }
        // Typed characters don't survive the trip to a remote computer; pastes do.
        switch Self.frontmostIsRemoteDesktop ? .paste : method {
        case .paste: paste(text, restoreClipboard: restoreClipboard)
        case .type: type(text)
        }
        return .inserted
    }

    // MARK: Remove ("scratch that")

    /// Deletes `text`, typed at `insertedAt`, from the focused field, only when that's provably
    /// safe. Where the app exposes its text (most do), the text right before the caret must still
    /// be exactly what was typed; it's selected and deleted in one keystroke. Where it doesn't,
    /// nothing may have been typed or clicked since, and it's removed with backspaces.
    func remove(_ text: String, insertedAt: Date) -> Bool {
        let length = text.utf16.count
        guard length > 0, Permissions.accessibilityGranted else { return false }
        let delete = CGKeyCode(kVK_Delete)
        switch Self.focusedCaret() {
        case .selection:
            return false // something is selected (e.g. an autocompletion): a Delete would hit that
        case .unavailable:
            break
        case .caret(let element, let caret):
            guard caret >= length else { return false }
            var range = CFRange(location: caret - length, length: length)
            guard let request = AXValueCreate(.cfRange, &range) else { return false }
            var result: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                          request, &result) == .success, let before = result as? String {
                guard before == text,
                      AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, request) == .success
                else { return false }
                postShortcut(key: delete, flags: [])
                return true
            }
        }
        // The app doesn't expose its text: fall back to backspaces, but only if you haven't typed
        // or clicked in another app since it was inserted (the dictation key itself doesn't count).
        guard !InputActivity.hasActivity(since: insertedAt), text.count <= 500, !text.contains("\n") else { return false }
        for _ in 0..<text.count { postShortcut(key: delete, flags: []) }
        return true
    }

    private enum Caret {
        case caret(AXUIElement, Int)
        case selection
        case unavailable
    }

    /// The focused text element and its caret position.
    private static func focusedCaret() -> Caret {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unavailable }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return .unavailable }
        var selection = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &selection) else { return .unavailable }
        return selection.length == 0 ? .caret(element, selection.location) : .selection
    }

    func copy(_ text: String) {
        restoreNow()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: Paste

    private func paste(_ text: String, restoreClipboard: Bool) {
        restoreNow() // a previous paste still waiting to restore gives the clipboard back first
        pastingRemotely = Self.frontmostIsRemoteDesktop
        pasteTarget = testTargetPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        remoteViewerRead = false
        pasteCount += 1
        pasteTaken = restoreClipboard && !pastingRemotely ? false : nil
        onPasteTaken = nil

        if restoreClipboard {
            savedItems = snapshot()
            promisedText = text
            let item = NSPasteboardItem()
            item.setDataProvider(self, forTypes: [.string])
            // Well-behaved clipboard managers skip these, so they don't read (and trigger) the
            // promise. Remote-desktop viewers skip them too, and they must copy this one across.
            if !pastingRemotely {
                item.setString("", forType: Self.transientType)
                item.setString("", forType: Self.concealedType)
            }
            pasteboard.clearContents()
            pasteboard.writeObjects([item])
            promiseChangeCount = pasteboard.changeCount
            // Safety net if the app never asks for the data (focus on a non-text element). Generous,
            // because a busy app (Electron) may read the clipboard late.
            if !pastingRemotely { scheduleRestore(after: 8.0) }
        } else {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        if pastingRemotely {
            // ⌘V goes on to the remote computer, which pastes its own clipboard: the viewer has to
            // copy the text across first. Send ⌘V once it has read the text (the data provider
            // brings this forward), or after a second for viewers that only notice the clipboard now and then.
            scheduleRemotePaste(after: 1.0)
        } else {
            sendPaste()
        }
    }

    private func sendPaste() {
        pasteSentAt = .now
        postShortcut(key: Self.keyCode(for: "v") ?? CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
    }

    private func scheduleRemotePaste(after delay: TimeInterval) {
        remotePaste?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.sendRemotePaste() }
        remotePaste = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func sendRemotePaste() {
        remotePaste?.cancel()
        remotePaste = nil
        sendPaste()
        AppLog.info("Pasted into a remote desktop (\(remoteViewerRead ? "after the viewer copied the text" : "the viewer hadn't read the text yet"))")
        if returnAfterRemotePaste {
            returnAfterRemotePaste = false
            postShortcut(key: CGKeyCode(kVK_Return), flags: [])
        }
        // The remote computer pastes after the round trip (some viewers only fetch the text then),
        // so keep the text on this Mac's clipboard a while before giving yours back.
        if savedItems != nil { scheduleRestore(after: 3.0) }
    }

    /// Remote-desktop viewers: typing or pasting there happens on another computer.
    private static let remoteDesktopApps: Set<String> = [
        "com.p5sys.jump.mac.viewer", "com.microsoft.rdc.macos", "com.apple.ScreenSharing", "com.teamviewer.TeamViewer",
        "com.philandro.anydesk", "com.carriez.rustdesk", "com.realvnc.vncviewer", "com.citrix.receiver.nomas",
        "com.vmware.horizon", "tv.parsec.www",
    ]

    static var frontmostIsRemoteDesktop: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(remoteDesktopApps.contains) ?? false
    }

    nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let provide = {
            onMainThread {
                item.setString(self.promisedText, forType: type)
                if self.pastingRemotely {
                    // The viewer is copying the text across: ⌘V can follow it shortly.
                    self.remoteViewerRead = true
                    if self.remotePaste != nil { self.scheduleRemotePaste(after: 0.15) }
                    return
                }
                // The app has the text. Your clipboard goes back once it shows up in the text box.
                let after = self.pasteSentAt.map { ContinuousClock.now - $0 } ?? .zero
                if self.pasteTaken == false {
                    self.pasteTaken = true
                    AppLog.info("The pasted text was read \(Self.milliseconds(after)) ms after ⌘V")
                    self.onPasteTaken?()
                    self.onPasteTaken = nil
                }
                if self.landingWatch == nil, self.savedItems != nil { self.watchLanding(readAfter: after) }
            }
        }
        if Thread.isMainThread { provide() } else { DispatchQueue.main.sync(execute: provide) }
    }

    private func scheduleRestore(after delay: TimeInterval) {
        restoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restoreNow() }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Gives your clipboard back now. False if there was nothing to give back, or you copied
    /// something else in the meantime (which is left alone).
    @discardableResult
    func restoreNow() -> Bool {
        if remotePaste != nil { sendRemotePaste() } // don't lose a paste still on its way
        restoreWork?.cancel()
        restoreWork = nil
        landingWatch?.cancel()
        landingWatch = nil
        guard let saved = savedItems else { return false }
        savedItems = nil
        // Leave the clipboard alone if the user copied something else in the meantime.
        guard pasteboard.changeCount == promiseChangeCount else { return false }
        pasteboard.clearContents()
        // A password (marked concealed/transient by password managers) isn't put back: they clear
        // it on a timer, and writing it again would look like a fresh copy and keep it around.
        if !saved.isEmpty, !Self.isSecret(saved) { pasteboard.writeObjects(saved) }
        return true
    }

    private static func isSecret(_ items: [NSPasteboardItem]) -> Bool {
        items.contains { $0.types.contains(concealedType) || $0.types.contains(transientType) }
    }

    // MARK: Waiting for the paste to land

    /// The app has read the dictation. Your clipboard goes back once the dictation shows up in the
    /// text box, not straight away: a busy app (Claude, other Electron apps) may look at the
    /// clipboard first and read it again to paste a moment later, and would then paste your old
    /// clipboard instead of the dictation. Where the text box can't be read, the dictation stays on
    /// the clipboard for 1.5 s after the read, or three times as long as the app took to read it.
    private func watchLanding(readAfter: Duration) {
        restoreWork?.cancel() // the safety net for an app that never reads
        restoreWork = nil
        let paste = pasteCount
        let needle = Self.landingNeedle(promisedText)
        let pid = pasteTarget
        let sentAt = pasteSentAt ?? .now
        let readAt = ContinuousClock.now
        let blindWait = max(Duration.milliseconds(1500), readAfter * 3)
        // Seen not to have landed yet: worth waiting longer for a slow app.
        let watchedWait = max(blindWait, .seconds(4))
        let latest = max(sentAt + .seconds(8), readAt + .milliseconds(1500))
        landingWatch = Task { [weak self] in
            var readable = false // the text box answered at least once (or was too busy to answer in time)
            var landedAt: ContinuousClock.Instant?
            while !Task.isCancelled {
                if let pid, !needle.isEmpty {
                    let reading = await Task.detached(priority: .userInitiated) {
                        Self.textBeforeCaret(pid: pid, length: needle.utf16.count * 2 + 32)
                    }.value
                    switch reading {
                    case .text(let before):
                        readable = true
                        if Self.normalized(before).hasSuffix(needle) { landedAt = .now }
                    case .busy:
                        readable = true
                    case .unreadable:
                        break
                    }
                }
                if landedAt != nil || ContinuousClock.now >= min(readAt + (readable ? watchedWait : blindWait), latest) { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard !Task.isCancelled, let self, self.pasteCount == paste else { return }
            let old = readable && landedAt == nil ? self.savedItems.flatMap { Self.isSecret($0) ? nil : $0.first?.string(forType: .string) } : nil
            let restored = self.restoreNow()
            let took = Self.milliseconds((landedAt ?? .now) - sentAt)
            AppLog.info(!restored ? "Clipboard left as it is: something else was copied meanwhile"
                : landedAt != nil ? "Clipboard back: the dictation was in the text box \(took) ms after ⌘V"
                : readable ? "Clipboard back \(took) ms after ⌘V: the dictation hadn't shown up in the text box"
                : "Clipboard back \(took) ms after ⌘V (the text box can't be read)")
            if restored, let old, let pid { self.noteIfOldClipboardLands(old, pid: pid, paste: paste, sentAt: sentAt) }
        }
    }

    /// After giving your clipboard back without seeing the dictation land: notes in the log if the
    /// app then pastes your old clipboard instead (never what it was).
    private func noteIfOldClipboardLands(_ old: String, pid: pid_t, paste: Int, sentAt: ContinuousClock.Instant) {
        let needle = Self.landingNeedle(old)
        guard !needle.isEmpty else { return }
        Task { [weak self] in
            let until = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < until {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.pasteCount == paste else { return }
                let reading = await Task.detached(priority: .utility) {
                    Self.textBeforeCaret(pid: pid, length: needle.utf16.count * 2 + 32)
                }.value
                if case .text(let before) = reading, Self.normalized(before).hasSuffix(needle) {
                    AppLog.error("The app pasted the clipboard from before the dictation, \(Self.milliseconds(.now - sentAt)) ms after ⌘V")
                    return
                }
            }
        }
    }

    private enum Reading {
        case text(String)
        /// The app didn't answer in time.
        case busy
        /// No text box whose text can be read.
        case unreadable
    }

    /// The text just before the caret (up to `length` UTF-16 units) in app `pid`'s focused text box.
    nonisolated private static func textBeforeCaret(pid: pid_t, length: Int) -> Reading {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var focused: CFTypeRef?
        let gotFocus = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        if gotFocus == .cannotComplete { return .busy }
        guard gotFocus == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unreadable }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        var range: CFTypeRef?
        let gotRange = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range)
        if gotRange == .cannotComplete { return .busy }
        var selection = CFRange()
        guard gotRange == .success, let range, CFGetTypeID(range) == AXValueGetTypeID(),
              AXValueGetValue(range as! AXValue, .cfRange, &selection),
              selection.location >= 0, selection.location < Int(Int32.max) else { return .unreadable }
        let caret = selection.location
        let start = max(0, caret - length)
        var wanted = CFRange(location: start, length: caret - start)
        if let request = AXValueCreate(.cfRange, &wanted) {
            var result: CFTypeRef?
            let got = AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, request, &result)
            if got == .success, let text = result as? String { return .text(text) }
            if got == .cannotComplete { return .busy }
        }
        var value: CFTypeRef?
        let gotValue = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        if gotValue == .cannotComplete { return .busy }
        guard gotValue == .success, let text = value as? String else { return .unreadable }
        let units = Array(text.utf16)
        guard caret <= units.count else { return .unreadable }
        return .text(String(decoding: units[start..<caret], as: UTF16.self))
    }

    /// What marks the dictation in the text box: the end of its last line, as `normalized`.
    nonisolated private static func landingNeedle(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { normalized($0) }.last { !$0.isEmpty } ?? ""
        return String(line.suffix(24))
    }

    /// Text compared the way apps may change it on the way in: runs of spaces, line breaks and
    /// non-breaking spaces become one space (none at the ends), and curly quotes straight ones.
    nonisolated private static func normalized(_ text: some StringProtocol) -> String {
        var out = ""
        var space = false
        for character in text {
            if character.isWhitespace { space = true; continue }
            if space, !out.isEmpty { out.append(" ") }
            space = false
            switch character {
            case "\u{2018}", "\u{2019}": out.append("'")
            case "\u{201C}", "\u{201D}": out.append("\"")
            default: out.append(character)
            }
        }
        return out
    }

    nonisolated private static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
    }

    private func snapshot() -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    // MARK: Keystrokes

    /// ⌘C in the focused app (voice editing reads the selection this way when Accessibility can't).
    func sendCopy() {
        guard Permissions.accessibilityGranted else { return }
        postShortcut(key: Self.keyCode(for: "c") ?? CGKeyCode(kVK_ANSI_C), flags: .maskCommand)
    }

    /// Return, to send a message (per-app rule). Queued after the paste's ⌘V, so it lands after the text.
    func pressReturn() {
        guard Permissions.accessibilityGranted else { return }
        if remotePaste != nil { returnAfterRemotePaste = true; return }
        postShortcut(key: CGKeyCode(kVK_Return), flags: [])
    }

    /// Apps where Return sends the message: there a spoken "new line" must be Shift+Return.
    private static let chatApps: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.hnc.Discord", "net.whatsapp.WhatsApp",
        "desktop.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop", "com.microsoft.teams2", "com.microsoft.teams",
        "org.whispersystems.signal-desktop", "com.facebook.archon", "com.openai.chat", "com.anthropic.claudefordesktop",
        "us.zoom.xos", "jp.naver.line.mac", "im.riot.app", "com.mattermost.desktop",
        // Browsers: web chats (ChatGPT, Slack, WhatsApp Web…) send on Return too; Shift+Return is
        // a plain line break in ordinary web text fields.
        "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac",
        "com.brave.Browser", "org.mozilla.firefox", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]

    /// Waits (up to `timeout`) for the app to take the last paste. nil: there's no telling.
    func waitUntilPasteTaken(timeout: Duration) async -> Bool? {
        let paste = pasteCount
        let deadline = ContinuousClock.now + timeout
        while pasteTaken == false, pasteCount == paste, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return pasteCount == paste ? pasteTaken : nil
    }

    private func type(_ text: String) {
        pasteCount += 1
        pasteTaken = nil
        onPasteTaken = nil
        let inChat = NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(Self.chatApps.contains) ?? false
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            if index > 0 { postShortcut(key: CGKeyCode(kVK_Return), flags: inChat ? .maskShift : []) }
            typeLine(line)
        }
    }

    private func typeLine(_ text: String) {
        guard !text.isEmpty else { return }
        let source = CGEventSource(stateID: .privateState)
        // Apps reliably accept up to 20 UTF-16 units per synthesized event. Chunk on character
        // boundaries so emoji and combined characters are never split.
        var chunks: [[UniChar]] = [[]]
        for character in text {
            let units = Array(String(character).utf16)
            if chunks[chunks.count - 1].count + units.count > 20 { chunks.append([]) }
            chunks[chunks.count - 1] += units
        }
        for var chunk in chunks where !chunk.isEmpty {
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                post(event)
            }
        }
    }

    private func postShortcut(key: CGKeyCode, flags: CGEventFlags) {
        // A private event source ignores keys the user is physically holding (e.g. the trigger key),
        // so the target sees exactly ⌘V.
        let source = CGEventSource(stateID: .privateState)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: keyDown)
            event?.flags = flags
            if let event { post(event) }
        }
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: InputActivity.ownEventMarker)
        if let testTargetPID { event.postToPid(testTargetPID) } else { event.post(tap: .cghidEventTap) }
    }

    /// Finds the key that types `character` in the current layout, so ⌘V works on Dvorak, AZERTY, etc.
    private static func keyCode(for character: Character) -> CGKeyCode? {
        guard
            let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        let target = String(character)

        return data.withUnsafeBytes { raw -> CGKeyCode? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                // With ⌘ held: layouts like "Dvorak – QWERTY ⌘" switch to QWERTY for shortcuts.
                let status = UCKeyTranslate(
                    layout, UInt16(code), UInt16(kUCKeyActionDisplay), UInt32((cmdKey >> 8) & 0xFF), UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars
                )
                if status == noErr, length > 0, String(utf16CodeUnits: chars, count: length) == target {
                    return CGKeyCode(code)
                }
            }
            return nil
        }
    }
}

/// Keys typed and clicks made in other apps, so "scratch that" knows whether you've touched the
/// text since it was inserted. Driftflow's own synthetic keystrokes are marked and ignored, and
/// hot keys and clicks on the pill never reach a global monitor.
@MainActor
enum InputActivity {
    nonisolated static let ownEventMarker: Int64 = 0x44524654 // "DRFT"
    private static var lastActivity: Date?
    private static var monitor: Any?

    static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == ownEventMarker { return }
            onMainThread { lastActivity = Date() }
        }
    }

    /// True if anything happened since `date`, or if we can't tell (monitor not running).
    static func hasActivity(since date: Date) -> Bool {
        guard monitor != nil else { return true }
        return (lastActivity ?? .distantPast) > date
    }
}
