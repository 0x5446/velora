import AppKit
import ApplicationServices
import Carbon
import Foundation
import Velora

/// Context + hotwords captured while the user was still speaking. Handing
/// them to the pipeline as constant providers moves那两段工作 out of the
/// after-release critical path (their trace stages then measure ~0ms).
struct MacPreparedPipelineContext: Sendable {
    var snapshot: ContextSnapshot
    var hotwords: [HotwordCandidate]
    var correctionExamples: [VeloraCorrectionExample]
}

struct MacPreparedContextProvider: ContextProvider {
    var snapshot: ContextSnapshot

    func currentSnapshot(for request: PipelineRunRequest) async -> ContextSnapshot {
        var snapshot = snapshot
        snapshot.mode = request.mode
        snapshot.languagePair = request.targetLanguage.map { "\(request.sourceLanguage)-\($0)" }
        return snapshot
    }
}

struct MacPreparedMemoryStore: MemoryStore {
    var hotwords: [HotwordCandidate]
    var correctionExamples: [VeloraCorrectionExample]

    func rankHotwords(for snapshot: ContextSnapshot, limit: Int) async throws -> [HotwordCandidate] {
        Array(hotwords.prefix(limit))
    }

    func recentCorrectionExamples(limit: Int) -> [VeloraCorrectionExample] {
        Array(correctionExamples.prefix(limit))
    }
}

extension Duration {
    var milliseconds: Int {
        let components = components
        return Int(components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
    }
}

extension String {
    func oneLinePreview(maxLength: Int) -> String {
        let preview = split(whereSeparator: \.isNewline).joined(separator: " ")
        guard preview.count > maxLength else {
            return preview
        }
        return String(preview.prefix(maxLength)) + "..."
    }
}

struct MacContextProvider: ContextProvider {
    func currentSnapshot(for request: PipelineRunRequest) async -> ContextSnapshot {
        await MainActor.run {
            let app = NSWorkspace.shared.frontmostApplication
            let appBundle = app?.bundleIdentifier ?? "unknown"
            let windowTitle = VeloraTextSanitizer.contextText(Self.focusedWindowTitle(), maxLength: 160)
            let selectedText = VeloraTextSanitizer.contextText(Self.focusedSelectedText(), maxLength: 800)
            let nearbyText = selectedText.isEmpty
                ? VeloraTextSanitizer.contextText(Self.focusedValuePreview(), maxLength: 400)
                : selectedText
            let languagePair = request.targetLanguage.map { "\(request.sourceLanguage)-\($0)" }

            return ContextSnapshot(
                appBundle: appBundle,
                windowTitle: windowTitle,
                selectedText: selectedText,
                nearbyText: nearbyText,
                mode: request.mode,
                languagePair: languagePair,
                privacyScope: "ephemeral"
            )
        }
    }

    private static func focusedWindowTitle() -> String {
        guard AXIsProcessTrusted(),
              let appElement = frontmostApplicationElement(),
              let window = copyAXElementAttribute(appElement, kAXFocusedWindowAttribute),
              let title = copyAXAttribute(window, kAXTitleAttribute) as? String else {
            return ""
        }
        return title
    }

    static func focusedSelectedText() -> String {
        guard AXIsProcessTrusted(),
              let element = focusedElement(),
              !isSensitiveContext(element),
              let selectedText = copyAXAttribute(element, kAXSelectedTextAttribute) as? String else {
            return ""
        }
        return selectedText
    }

    /// Lightweight synchronous screen context for hotword extraction at
    /// recording start (skips password/secure fields).
    static func quickScreenContext() -> (windowTitle: String, nearbyText: String) {
        let title = VeloraTextSanitizer.contextText(focusedWindowTitle(), maxLength: 160)
        let selected = VeloraTextSanitizer.contextText(focusedSelectedText(), maxLength: 400)
        let nearby = selected.isEmpty
            ? VeloraTextSanitizer.contextText(focusedValuePreview(), maxLength: 400)
            : selected
        return (title, nearby)
    }

    /// Universal selection capture for Command mode: tries AX first (instant,
    /// zero side effects), then falls back to a lossless synthetic ⌘C with
    /// immediate pasteboard snapshot/restore for Electron, Chrome, VS Code,
    /// and terminals where AX does not expose `kAXSelectedTextAttribute`.
    /// Never runs when secure input or a password field is focused.
    static func captureSelectedTextForCommand() -> String {
        guard AXIsProcessTrusted() else { return "" }
        if IsSecureEventInputEnabled() { return "" }
        if let element = focusedElement() {
            if isSensitiveContext(element) {
                return ""
            }
            if let axText = copyAXAttribute(element, kAXSelectedTextAttribute) as? String,
               !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return axText
            }
            // If AX explicitly exposes a caret range with length == 0, there is
            // no selection — do not trigger synthetic ⌘C (avoids empty-line copy
            // side effects in editors like VS Code/Cursor).
            if let rangeLength = selectedRangeLength(element), rangeLength == 0 {
                return ""
            }
        }

        let pasteboard = NSPasteboard.general
        let snapshot = MacPasteboardSnapshot.capture(from: pasteboard)
        let beforeCount = pasteboard.changeCount
        guard postCopyKeyChord() else { return "" }

        var copied = ""
        var wasEmptySelectionCopy = false
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.01)
            if pasteboard.changeCount != beforeCount {
                wasEmptySelectionCopy = isEmptySelectionLineCopy(pasteboard)
                if !wasEmptySelectionCopy {
                    copied = pasteboard.string(forType: .string) ?? ""
                }
                break
            }
        }
        if pasteboard.changeCount != beforeCount {
            snapshot.restoreIfUnchanged(to: pasteboard, expectedChangeCount: pasteboard.changeCount)
        }
        return wasEmptySelectionCopy ? "" : copied
    }

    private static func selectedRangeLength(_ element: AXUIElement) -> Int? {
        guard let rawRange = copyAXAttribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(rawRange) == AXValueGetTypeID() else {
            return nil
        }
        var selectedRange = CFRange()
        let axValue = rawRange as! AXValue
        guard AXValueGetValue(axValue, .cfRange, &selectedRange),
              selectedRange.location >= 0,
              selectedRange.length >= 0 else {
            return nil
        }
        return selectedRange.length
    }

    /// VS Code / Cursor / Windsurf (`editor.emptySelectionClipboard = true`)
    /// copy the full current line on ⌘C even when nothing is selected, tagging
    /// `org.chromium.web-custom-data` (UTF-16LE pickle) with
    /// `"isFromEmptySelection":true`. Detect that marker so Command mode treats
    /// it as no selection instead of rewriting an unintended line.
    private static func isEmptySelectionLineCopy(_ pasteboard: NSPasteboard) -> Bool {
        let customType = NSPasteboard.PasteboardType("org.chromium.web-custom-data")
        if let data = pasteboard.data(forType: customType) {
            if let utf8 = String(data: data, encoding: .utf8),
               utf8.contains("\"isFromEmptySelection\":true") {
                return true
            }
            if let utf16 = String(data: data, encoding: .utf16LittleEndian),
               utf16.contains("\"isFromEmptySelection\":true") {
                return true
            }
        }
        return false
    }

    private static func postCopyKeyChord() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private static func focusedValuePreview() -> String {
        guard AXIsProcessTrusted(),
              let element = focusedElement(),
              !isSensitiveContext(element),
              let value = copyAXAttribute(element, kAXValueAttribute) as? String else {
            return ""
        }

        // Context must be local to the insertion point. Prefix-truncating the
        // whole AXValue gave terminals and long documents their oldest text,
        // which is usually the least relevant part. AX ranges use NSString
        // offsets, so slice in UTF-16 space and keep a little more history than
        // look-ahead. If the host exposes no caret range, the tail is the safest
        // fallback for append-oriented fields and terminal grids.
        let nsValue = value as NSString
        if let rawRange = copyAXAttribute(element, kAXSelectedTextRangeAttribute),
           CFGetTypeID(rawRange) == AXValueGetTypeID() {
            var selectedRange = CFRange()
            let axValue = rawRange as! AXValue
            if AXValueGetValue(axValue, .cfRange, &selectedRange),
               selectedRange.location >= 0,
               selectedRange.length >= 0,
               selectedRange.location <= nsValue.length {
                let caretEnd = min(nsValue.length, selectedRange.location + selectedRange.length)
                let lower = max(0, selectedRange.location - 280)
                let upper = min(nsValue.length, caretEnd + 120)
                if upper > lower {
                    return nsValue.substring(with: NSRange(location: lower, length: upper - lower))
                }
            }
        }

        let lower = max(0, nsValue.length - 400)
        return nsValue.substring(from: lower)
    }

    /// Design §10.3: never read from password fields — neither for context
    /// prompting nor for learning. Secure input flag + secure-field subrole
    /// cover native AND web password inputs.
    private static func isSensitiveContext(_ element: AXUIElement) -> Bool {
        if IsSecureEventInputEnabled() {
            return true
        }
        if let subrole = copyAXAttribute(element, kAXSubroleAttribute) as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        return false
    }

    private static let axMessagingTimeoutSeconds: Float = 0.3

    private static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, axMessagingTimeoutSeconds)
        return copyAXElementAttribute(systemWide, kAXFocusedUIElementAttribute)
    }

    private static func frontmostApplicationElement() -> AXUIElement? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return nil
        }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        return element
    }

    private static func copyAXAttribute(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success else {
            return nil
        }
        return value
    }

    private static func copyAXElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        let child = value as! AXUIElement
        AXUIElementSetMessagingTimeout(child, axMessagingTimeoutSeconds)
        return child
    }
}

struct MacPasteboardInsertionEngine: InsertionEngine {
    func insert(_ request: InsertionRequest) async throws -> InsertionResult {
        let start = ContinuousClock.now
        let outcome = await MainActor.run {
            MacPasteboardInserter.insert(request.text)
        }
        let elapsedMS = start.duration(to: ContinuousClock.now).milliseconds
        return InsertionResult(
            strategy: .pasteboard,
            inserted: outcome == .inserted,
            fallbackText: outcome == .inserted ? nil : request.text,
            latencyMS: elapsedMS
        )
    }
}

enum MacPasteboardInsertOutcome {
    case inserted
    case copiedNeedsAccessibility
    /// The release-time target app could not be brought back to front.
    /// Text stays on the clipboard; we never paste into whatever is frontmost.
    case targetUnavailable
    case failedToWrite
}

struct MacInsertionTarget: Equatable {
    var processIdentifier: pid_t
    var bundleIdentifier: String
    var localizedName: String

    var displayName: String {
        if !localizedName.isEmpty {
            return localizedName
        }
        if !bundleIdentifier.isEmpty {
            return bundleIdentifier
        }
        return "pid=\(processIdentifier)"
    }

    @MainActor
    static func captureFrontmost() -> MacInsertionTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        return MacInsertionTarget(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier ?? "",
            localizedName: app.localizedName ?? ""
        )
    }

    @MainActor
    func activateBeforeInsertion() -> Bool {
        guard let app = NSRunningApplication(processIdentifier: processIdentifier),
              !app.isTerminated else {
            return false
        }

        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(processIdentifier)
            let axResult = AXUIElementSetAttributeValue(
                appElement,
                kAXFrontmostAttribute as CFString,
                kCFBooleanTrue
            )
            if axResult == .success {
                return true
            }
        }

        return app.activate(options: [])
    }
}

@MainActor
enum MacPasteboardInserter {
    static func insert(
        _ text: String,
        target: MacInsertionTarget? = nil
    ) -> MacPasteboardInsertOutcome {
        guard !text.isEmpty else {
            return .failedToWrite
        }

        guard AXIsProcessTrusted() else {
            requestAccessibilityPermissionPrompt()
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
                ? .copiedNeedsAccessibility
                : .failedToWrite
        }

        let pasteboard = NSPasteboard.general
        let snapshot = MacPasteboardSnapshot.capture(from: pasteboard)
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            snapshot.restoreIfUnchanged(to: pasteboard)
            return .failedToWrite
        }
        // De-facto standard marker (org.nspasteboard.ConcealedType): clipboard
        // managers skip this transient dictation text instead of archiving it.
        pasteboard.setString(text, forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))

        let writtenChangeCount = pasteboard.changeCount
        // Fail closed: with a known target, never paste into whatever app
        // happens to be frontmost. Activation must succeed AND the frontmost
        // app must actually be the target before Cmd+V is posted.
        if let target {
            guard target.activateBeforeInsertion() else {
                return .targetUnavailable
            }
            // Cooperative activation can lose the race against the user's
            // live focus (or plain scheduling): re-assert briefly instead of
            // failing on a single 80ms check. Still fail-closed after ~0.5s.
            var isFront = false
            for _ in 0..<5 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                    isFront = true
                    break
                }
                _ = target.activateBeforeInsertion()
            }
            guard isFront else {
                return .targetUnavailable
            }
        }
        postCommandV()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            snapshot.restoreIfUnchanged(to: pasteboard, expectedChangeCount: writtenChangeCount)
        }

        return .inserted
    }

    private static func requestAccessibilityPermissionPrompt() {
        let options = [
            "AXTrustedCheckOptionPrompt": true,
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyDown = CGEvent(
            keyboardEventSource: source,
            virtualKey: CGKeyCode(kVK_ANSI_V),
            keyDown: true
        )
        let keyUp = CGEvent(
            keyboardEventSource: source,
            virtualKey: CGKeyCode(kVK_ANSI_V),
            keyDown: false
        )
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}

struct MacPasteboardSnapshot {
    private var changeCount: Int
    private var items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(from pasteboard: NSPasteboard) -> MacPasteboardSnapshot {
        let items = pasteboard.pasteboardItems?.map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { result, type in
                result[type] = item.data(forType: type)
            }
        } ?? []

        return MacPasteboardSnapshot(
            changeCount: pasteboard.changeCount,
            items: items
        )
    }

    func restoreIfUnchanged(to pasteboard: NSPasteboard, expectedChangeCount: Int? = nil) {
        let expected = expectedChangeCount ?? changeCount
        guard pasteboard.changeCount == expected else {
            return
        }

        pasteboard.clearContents()
        let restoredItems = items.map { itemData in
            let item = NSPasteboardItem()
            for (type, data) in itemData {
                item.setData(data, forType: type)
            }
            return item
        }
        if !restoredItems.isEmpty {
            pasteboard.writeObjects(restoredItems)
        }
    }
}

/// What we remember about the most recent successful insertion, so a quick
/// retry (re-dictating the same thing) or an undo in the target app can be
/// journaled as negative feedback. Detection is deterministic on purpose:
/// this signal demotes hotwords, and a false positive is worse than a miss.
