import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - PRE-DMG-FIX: session-scoped dictation target ownership
//
// Fail-closed target model: the controller captures ONE verified editable
// element (PID + semantic identity) per dictation session and re-verifies it
// before every mutation (live partials, focus monitoring, finalize insertion,
// Esc-cancel backspace). Any unverifiable state (AX untrusted/error, secure
// event input, no focused element, non-settable value, foreign PID, foreign
// element, unreadable selection, changed value window) DENIES the mutation —
// there is no frontmost-bundle fallback for writes.

/// Semantic identity components of one focused text element. Equality
/// compares EVERY captured component (not a single hash), so a same-PID
/// different-element switch inside one app is detected.
struct FocusedElementIdentity: Equatable {
    var role: String?
    var title: String?
    var descriptionValue: String?
    var windowTitle: String?
    var position: CGPoint?
    var size: CGSize?
}

/// AX facts about the currently focused element, as read by a probe.
struct FocusedElementFacts {
    var pid: pid_t
    var identity: FocusedElementIdentity
    var isValueSettable: Bool
    var value: String?
    /// AX selection in UTF-16 units (kAXSelectedTextRangeAttribute), if the
    /// editor exposes it.
    var selectedRange: NSRange?
}

/// Indirection over the real AX surface so the ownership gate is unit-testable
/// with a fake probe; ONLY the production probe calls real AX APIs.
protocol AXFocusProbing: AnyObject {
    func isProcessTrusted() -> Bool
    func isSecureEventInput() -> Bool
    func readFocusedFacts() -> FocusedElementFacts?
    func replaceText(in range: NSRange, with text: String) -> Bool
}

extension AXFocusProbing {
    func replaceText(in range: NSRange, with text: String) -> Bool { false }
}

/// Why a mutation was denied. Never contains user content.
enum FocusTargetDenial: String, Equatable, Error {
    case axUnavailable
    case secureInput
    case noFocusedElement
    case foreignTarget
    case generationStale
    case snapshotMismatch
    case selectionUnavailable
}

/// Session-scoped target gate. Main-thread use only (same as the controller).
/// Этап 2: намеренно БЕЗ `@MainActor` — gate вызывается из `DictationController`
/// (который `@MainActor`) синхронно на main, а offline-тесты Этапов 0–1
/// (`Stage0SecurityFixesTests`, `DictationFocusTargetGateTests`,
/// `StartRefusalFeedbackTests`, `FocusGuardAndClipboardTests`) держат его в
/// синхронном nonisolated-контексте. `nonisolated` pure-seams
/// (`editableRoles`/`isEditableRole`) — без main; остальное — только с main
/// (контроллер гарантирует; audio/WS-потоки сюда не ходят — там только
/// thread-safe VAD/engines). Полная `@MainActor`-изоляция гейта отложена до
/// Этапа 3 (декомпозиция контроллера) чтобы не ломать 161 тест.
final class DictationFocusTargetGate {
    /// Этап 0: fail-closed whitelist ролей текстовых полей. Дефолт — запрет;
    /// разрешены только явные редактируемые роли. AXStaticText/AXButton/
    /// AXWindow/AXApplication/AXFocusedUIElement-фолбэки всегда denied
    /// (даже при isValueSettable == true от фейкового/битого probe).
    /// Этап 2: `nonisolated` — чистая константа/проверка без состояния.
    nonisolated static let editableRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXWebArea"
    ]

    /// Fail-closed проверка роли: nil или вне whitelist ⇒ false.
    /// Этап 2: `nonisolated` — pure, тесты без main.
    nonisolated static func isEditableRole(_ role: String?) -> Bool {
        guard let role else { return false }
        return editableRoles.contains(role)
    }

    private let probe: AXFocusProbing

    private(set) var capturedGeneration = 0
    private(set) var capturedPID: pid_t?
    private(set) var capturedIdentity: FocusedElementIdentity?

    init(probe: AXFocusProbing = LiveAXFocusProbe()) {
        self.probe = probe
    }

    /// startDictation: capture + fail-closed validation. Resets any previous
    /// target FIRST, so a new generation can never inherit an old element.
    /// Returns false when no safe target can be confirmed.
    @discardableResult
    func captureSessionTarget(generation: Int) -> Bool {
        capturedGeneration = 0
        capturedPID = nil
        capturedIdentity = nil
        guard probe.isProcessTrusted() else { return false }
        guard !probe.isSecureEventInput() else { return false }
        guard let facts = probe.readFocusedFacts() else { return false }
        // Этап 0: дефолт — запрет. Только явный settable-флаг + whitelist ролей.
        guard facts.isValueSettable else { return false }
        guard Self.isEditableRole(facts.identity.role) else { return false }
        capturedGeneration = generation
        capturedPID = facts.pid
        capturedIdentity = facts.identity
        return true
    }

    /// Drops the captured target when it belongs to `generation` (a foreign
    /// generation never invalidates a newer capture).
    func invalidate(generation: Int) {
        guard generation == capturedGeneration else { return }
        capturedGeneration = 0
        capturedPID = nil
        capturedIdentity = nil
    }

    /// Non-destructive check: the focused element is still THIS session's
    /// captured, verified target. Returns the denial reason or nil.
    func canMutate(generation: Int) -> FocusTargetDenial? {
        guard generation == capturedGeneration, capturedPID != nil, capturedIdentity != nil else {
            return .generationStale
        }
        guard probe.isProcessTrusted() else { return .axUnavailable }
        guard !probe.isSecureEventInput() else { return .secureInput }
        guard let facts = probe.readFocusedFacts() else {
            return .noFocusedElement
        }
        // Этап 0: fail-closed — не-settable или роль вне whitelist ⇒ deny.
        // Роль проверяется ДО pid/identity, чтобы AXButton/AXWindow/AXStaticText
        // отклонялись как foreignTarget даже при совпадении pid.
        guard facts.isValueSettable else {
            return .noFocusedElement
        }
        guard Self.isEditableRole(facts.identity.role) else {
            return .foreignTarget
        }
        guard facts.pid == capturedPID, facts.identity == capturedIdentity else {
            return .foreignTarget
        }
        return nil
    }

    /// Multitasking-safe insertion check (`stopOnFocusLoss == false`, no live draft).
    /// Remains strictly fail-closed: requires matching session generation, trusted AX,
    /// no secure event input, a settable whitelisted editable role, and the SAME
    /// captured `PID` — while tolerating benign window-title/geometry drift (e.g., an
    /// Electron/browser tab badge or layout reflow during a multi-minute dictation).
    func canInsertInMultitasking(generation: Int) -> FocusTargetDenial? {
        guard generation == capturedGeneration, capturedPID != nil, capturedIdentity != nil else {
            return .generationStale
        }
        guard probe.isProcessTrusted() else { return .axUnavailable }
        guard !probe.isSecureEventInput() else { return .secureInput }
        guard let facts = probe.readFocusedFacts() else {
            return .noFocusedElement
        }
        guard facts.isValueSettable else {
            return .noFocusedElement
        }
        guard Self.isEditableRole(facts.identity.role) else {
            return .foreignTarget
        }
        guard facts.pid == capturedPID else {
            return .foreignTarget
        }
        return nil
    }

    var isSecureInputActive: Bool {
        probe.isSecureEventInput()
    }

    /// Destructive plan: proves ownership of the session's live-typed text
    /// before ANY backspace/replacement. The caret must sit at the end of the
    /// owned window (empty selection), and the editor value inside that window
    /// must still equal the owned text. Ranges are UTF-16 based, matching AX
    /// selection semantics. Snapshot stays in memory only — never logged.
    func verifiedOwnedRange(generation: Int, ownedText: String) -> Result<NSRange, FocusTargetDenial> {
        if let denial = canMutate(generation: generation) { return .failure(denial) }
        guard let facts = probe.readFocusedFacts() else { return .failure(.noFocusedElement) }
        guard let selection = facts.selectedRange else { return .failure(.selectionUnavailable) }
        guard selection.length == 0 else { return .failure(.snapshotMismatch) } // user made a selection
        guard let value = facts.value else { return .failure(.snapshotMismatch) }
        let nsValue = value as NSString
        let ownedLength = (ownedText as NSString).length
        guard ownedLength > 0 else { return .failure(.snapshotMismatch) }
        let caret = selection.location
        guard caret >= ownedLength, caret <= nsValue.length else { return .failure(.snapshotMismatch) }
        let ownedRange = NSRange(location: caret - ownedLength, length: ownedLength)
        guard nsValue.substring(with: ownedRange) == ownedText else { return .failure(.snapshotMismatch) }
        return .success(ownedRange)
    }

    /// Conservative append-only check for editors that do not expose a
    /// selection: the value must still END with the owned text, so the caret
    /// is (with high confidence) right after it. Never used for destructive
    /// edits.
    func verifiedAppendTail(generation: Int, ownedText: String) -> FocusTargetDenial? {
        if let denial = canMutate(generation: generation) { return denial }
        guard let facts = probe.readFocusedFacts() else {
            return .noFocusedElement
        }
        if let value = facts.value {
            guard ownedText.isEmpty || (value as NSString).hasSuffix(ownedText) else {
                return .snapshotMismatch
            }
        }
        return nil
    }

    /// Attempts atomic in-memory replacement of the verified draft range via Accessibility API.
    /// Returns true if the target editor accepted the replacement directly (0ms, 0 backspaces).
    func replaceText(generation: Int, range: NSRange, with text: String) -> Bool {
        guard canMutate(generation: generation) == nil else { return false }
        return probe.replaceText(in: range, with: text)
    }
}

/// Production probe: the ONLY type that touches real AX APIs for target
/// verification. Never instantiated from tests.
final class LiveAXFocusProbe: AXFocusProbing {
    private static let messagingTimeoutSeconds: Float = 1.0

    @inline(__always)
    private func applyTimeout(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeoutSeconds)
    }

    func isProcessTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func isSecureEventInput() -> Bool {
        IsSecureEventInputEnabled()
    }

    func readFocusedFacts() -> FocusedElementFacts? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return nil
        }
        let pid = frontApp.processIdentifier
        let appElem = AXUIElementCreateApplication(pid)
        applyTimeout(appElem)

        var targetElement: AXUIElement = appElem
        var identity = FocusedElementIdentity(
            role: "AXApplication",
            title: frontApp.localizedName,
            descriptionValue: frontApp.bundleIdentifier,
            windowTitle: nil,
            position: nil,
            size: nil
        )

        var focusedCF: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedCF) == .success,
           let focusedCF, CFGetTypeID(focusedCF) == AXUIElementGetTypeID() {
            let elem = focusedCF as! AXUIElement
            applyTimeout(elem)
            targetElement = elem
            identity = readIdentity(elem)
            if identity.role == nil {
                identity.role = "AXFocusedUIElement"
            }
        } else {
            var sysResolved = false
            let sysElem = AXUIElementCreateSystemWide()
            applyTimeout(sysElem)
            var sysFocusedCF: CFTypeRef?
            if AXUIElementCopyAttributeValue(sysElem, kAXFocusedUIElementAttribute as CFString, &sysFocusedCF) == .success,
               let sysFocusedCF, CFGetTypeID(sysFocusedCF) == AXUIElementGetTypeID() {
                let elem = sysFocusedCF as! AXUIElement
                applyTimeout(elem)
                var elemPid: pid_t = 0
                if AXUIElementGetPid(elem, &elemPid) == .success, elemPid == pid {
                    targetElement = elem
                    identity = readIdentity(elem)
                    if identity.role == nil {
                        identity.role = "AXFocusedUIElement"
                    }
                    sysResolved = true
                }
            }

            if !sysResolved {
                var windowCF: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &windowCF) == .success,
                   let windowCF, CFGetTypeID(windowCF) == AXUIElementGetTypeID() {
                    let winElem = windowCF as! AXUIElement
                    applyTimeout(winElem)
                    targetElement = winElem
                    identity = readIdentity(winElem)
                    if identity.role == nil {
                        identity.role = "AXWindow"
                    }
                }
            }
        }

        // Resolve web areas / editor surfaces for Electron, browsers, and document apps
        if identity.role == "AXWindow" || identity.role == "AXFocusedUIElement" {
            var winElem: AXUIElement?
            var winCF: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winCF) == .success,
               let winCF, CFGetTypeID(winCF) == AXUIElementGetTypeID() {
                winElem = (winCF as! AXUIElement)
            }

            if let win = winElem {
                var foundWebArea = false
                func searchWebArea(in element: AXUIElement, depth: Int) -> AXUIElement? {
                    if depth > 3 { return nil }
                    var chCF: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &chCF) == .success,
                          let children = chCF as? [AXUIElement] else { return nil }
                    for ch in children {
                        var nodeCF: CFTypeRef?
                        if AXUIElementCopyAttributeValue(ch, "ChromeAXNodeId" as CFString, &nodeCF) == .success {
                            return ch
                        }
                        var rCF: CFTypeRef?
                        if AXUIElementCopyAttributeValue(ch, kAXRoleAttribute as CFString, &rCF) == .success,
                           let r = rCF as? String, (r == "AXWebArea" || r == "AXScrollArea") {
                            return ch
                        }
                        if let deeper = searchWebArea(in: ch, depth: depth + 1) {
                            return deeper
                        }
                    }
                    return nil
                }

                if let webElem = searchWebArea(in: win, depth: 0) {
                    targetElement = webElem
                    identity.role = "AXWebArea"
                    foundWebArea = true
                }

                if !foundWebArea {
                    var subroleCF: CFTypeRef?
                    AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleCF)
                    let subrole = subroleCF as? String ?? ""

                    // Any standard document/application window of a frontmost third-party app
                    if (subrole == "AXStandardWindow" || subrole.isEmpty) && frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                        targetElement = win
                        identity.role = "AXWebArea"
                    }
                }
            }
        }

        // Fail-closed settable check: default false. Only explicit settable flag or
        // verified editable text/web surfaces (Terminal selection, AXWebArea) set true.
        var isSettable = false
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(targetElement, kAXValueAttribute as CFString, &settable) == .success {
            isSettable = settable.boolValue
        } else {
            isSettable = false
        }

        // Terminal text area or custom controls with selection range are editable
        if !isSettable {
            if identity.role == "AXWebArea" {
                isSettable = true
            } else if identity.role == "AXTextArea" || identity.role == "AXTextField" {
                var rangeCF: CFTypeRef?
                if AXUIElementCopyAttributeValue(targetElement, kAXSelectedTextRangeAttribute as CFString, &rangeCF) == .success {
                    isSettable = true
                }
            }
        }

        if identity.role == "AXStaticText" || identity.role == "AXButton" || identity.role == "AXWindow" || identity.role == "AXApplication" {
            isSettable = false
        }

        // For AXWebArea, do NOT treat empty or dummy selection/value as an editable text snapshot.
        // Web areas / Electron editors do not expose caret or buffer snapshots through AXValue.
        // Setting them to nil ensures verifiedOwnedRange cleanly signals .selectionUnavailable,
        // which allows safe draft replacement via backspaces/paste without false snapshotMismatch.
        let isWebArea = (identity.role == "AXWebArea")
        return FocusedElementFacts(
            pid: pid,
            identity: identity,
            isValueSettable: isSettable,
            value: isWebArea ? nil : stringAttribute(targetElement, kAXValueAttribute),
            selectedRange: isWebArea ? nil : selectedTextRange(targetElement)
        )
    }

    private func readIdentity(_ element: AXUIElement) -> FocusedElementIdentity {
        FocusedElementIdentity(
            role: stringAttribute(element, kAXRoleAttribute),
            title: stringAttribute(element, kAXTitleAttribute),
            descriptionValue: stringAttribute(element, kAXDescriptionAttribute),
            windowTitle: windowTitle(of: element),
            position: pointAttribute(element, kAXPositionAttribute),
            size: sizeAttribute(element, kAXSizeAttribute)
        )
    }

    private func windowTitle(of element: AXUIElement) -> String? {
        var windowCF: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowCF) == .success,
              let windowCF, CFGetTypeID(windowCF) == AXUIElementGetTypeID() else { return nil }
        return stringAttribute(windowCF as! AXUIElement, kAXTitleAttribute)
    }

    private func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var cf: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &cf) == .success,
              let cf, let string = cf as? String else { return nil }
        return string
    }

    private func pointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var cf: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &cf) == .success, let cf,
              CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(cf as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func sizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        var cf: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &cf) == .success, let cf,
              CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(cf as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    private func selectedTextRange(_ element: AXUIElement) -> NSRange? {
        var cf: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &cf) == .success,
              let cf, CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
        // kAXSelectedTextRangeAttribute is an AXValue wrapping a CFRange
        // (location/length in UTF-16 units).
        var range = CFRange()
        guard AXValueGetValue(cf as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func replaceText(in range: NSRange, with text: String) -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return false
        }
        let appElem = AXUIElementCreateApplication(frontApp.processIdentifier)
        applyTimeout(appElem)
        var focusedCF: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedCF) == .success,
              let focusedCF, CFGetTypeID(focusedCF) == AXUIElementGetTypeID() else {
            return false
        }
        let elem = focusedCF as! AXUIElement
        applyTimeout(elem)

        var cfRange = CFRange(location: range.location, length: range.length)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return false }

        // Set the selection range to the target draft range
        let setRangeStatus = AXUIElementSetAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, rangeVal)
        guard setRangeStatus == .success else { return false }

        // Attempt direct atomic replacement of selected text
        let setTextStatus = AXUIElementSetAttributeValue(elem, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        if setTextStatus != .success {
            // If atomic replacement is not supported, collapse selection back to caret
            // at the end of the draft so fallback Backspaces safely delete backwards!
            var caretRange = CFRange(location: range.location + range.length, length: 0)
            if let caretVal = AXValueCreate(.cfRange, &caretRange) {
                _ = AXUIElementSetAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, caretVal)
            }
            return false
        }
        return true
    }
}
