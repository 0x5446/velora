import AppKit
import Carbon
import Foundation

final class MacEscapeHotKeyCenter {
    private static let signature = OSType(UInt32(ascii: "VESC"))
    private static let hotKeyID = UInt32(99)

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var enabled = false
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !self.enabled else {
                return
            }
            do {
                try register()
                self.enabled = true
            } catch {
                unregisterHotKey()
                self.enabled = false
            }
        } else {
            unregisterHotKey()
            self.enabled = false
        }
    }

    func invalidate() {
        unregisterHotKey()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        enabled = false
    }

    deinit {
        invalidate()
    }

    private func register() throws {
        try installHandlerIfNeeded()

        let hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: Self.hotKeyID
        )
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newRef
        )

        guard status == noErr, let newRef else {
            throw MacGlobalHotKeyCenter.HotKeyError.registerFailed(status)
        }

        hotKeyRef = newRef
    }

    private func unregisterHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() throws {
        guard eventHandlerRef == nil else {
            return
        }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData else {
                    return noErr
                }

                let center = Unmanaged<MacEscapeHotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )

                guard hotKeyID.signature == MacEscapeHotKeyCenter.signature,
                      hotKeyID.id == MacEscapeHotKeyCenter.hotKeyID else {
                    return noErr
                }

                center.handler()
                return noErr
            },
            1,
            &eventType,
            selfPointer,
            &eventHandlerRef
        )

        guard installStatus == noErr else {
            throw MacGlobalHotKeyCenter.HotKeyError.installHandlerFailed(installStatus)
        }
    }
}

final class MacEscapeEventTap {
    private let enabledQueue = DispatchQueue(label: "app.velora.mac.escape-event-tap")
    private var enabled = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
        install()
    }

    func setEnabled(_ enabled: Bool) {
        enabledQueue.sync {
            self.enabled = enabled
        }
    }

    func invalidate() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        setEnabled(false)
    }

    deinit {
        invalidate()
    }

    private func install() {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userData in
                guard let userData else {
                    return Unmanaged.passUnretained(event)
                }

                let bridge = Unmanaged<MacEscapeEventTap>.fromOpaque(userData).takeUnretainedValue()
                return bridge.handle(type: type, event: event)
            },
            userInfo: selfPointer
        ) else {
            return
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown,
              event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape) else {
            return Unmanaged.passUnretained(event)
        }

        let shouldCancel = enabledQueue.sync { enabled }
        guard shouldCancel else {
            return Unmanaged.passUnretained(event)
        }

        handler()
        return nil
    }
}

/// Owns the physical Fn key at the session event-tap level so a bare Fn press
/// can be swallowed before macOS's own "press 🌐 key to switch input source"
/// handling ever sees it. `NSEvent` global/local monitors can only observe
/// `flagsChanged`, never consume it, which is why the system action used to
/// fire alongside (or instead of) Velora's own action.
final class MacFunctionKeyEventTap {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let handler: (CGEvent) -> Bool

    init(handler: @escaping (CGEvent) -> Bool) {
        self.handler = handler
        install()
    }

    func invalidate() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    deinit {
        invalidate()
    }

    private func install() {
        let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userData in
                guard let userData else {
                    return Unmanaged.passUnretained(event)
                }

                let bridge = Unmanaged<MacFunctionKeyEventTap>.fromOpaque(userData).takeUnretainedValue()
                return bridge.handle(type: type, event: event)
            },
            userInfo: selfPointer
        ) else {
            return
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }

        return handler(event) ? nil : Unmanaged.passUnretained(event)
    }
}

final class MacGlobalHotKeyCenter {
    enum HotKeyError: Error {
        case registerFailed(OSStatus)
        case installHandlerFailed(OSStatus)
    }

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private var functionKeyEventTap: MacFunctionKeyEventTap?
    private var pendingFunctionWorkItem: DispatchWorkItem?
    private var lastModifierFlags: CGEventFlags = []
    private var functionComboTriggered = false
    private var functionDownAt: Date?
    private var activeFunctionInvocation: MacHotKeyInvocation?
    private var carbonDownAt: [UInt32: Date] = [:]
    private var functionMappings: [MacHotKeyPreset: MacHotKeyInvocation] = [:]
    private var handler: ((MacHotKeyEvent) -> Void)?

    /// When true, a bare Fn press fires without the Fn⇧ disambiguation delay.
    /// Set by the controller while a capture flow is active, so stopping a
    /// recording never pays the 140ms wait.
    var prefersImmediateBareFunction: (() -> Bool)?

    func register(
        preferences: MacHotKeyPreferences,
        handler: @escaping (MacHotKeyEvent) -> Void
    ) throws {
        unregister()
        self.handler = handler
        functionMappings = [:]
        if preferences.capture.usesFunctionModifier {
            functionMappings[preferences.capture] = .capture
        }
        if preferences.translate.usesFunctionModifier, functionMappings[preferences.translate] == nil {
            functionMappings[preferences.translate] = .translate
        }
        if preferences.command.usesFunctionModifier, functionMappings[preferences.command] == nil {
            functionMappings[preferences.command] = .command
        }

        let carbonAssignments: [(preset: MacHotKeyPreset, invocation: MacHotKeyInvocation, id: UInt32)] = [
            (preferences.capture, .capture, 1),
            (preferences.translate, .translate, 2),
            (preferences.command, .command, 3),
        ].filter { $0.preset.carbonRegistration != nil }

        if !carbonAssignments.isEmpty {
            try installCarbonHandlerIfNeeded()
            var registeredPresets = Set<MacHotKeyPreset>()
            for assignment in carbonAssignments where !registeredPresets.contains(assignment.preset) {
                try registerCarbonHotKey(assignment.preset, id: assignment.id)
                registeredPresets.insert(assignment.preset)
            }
        }

        if !functionMappings.isEmpty {
            installFunctionKeyEventTap()
        }
    }

    func unregister() {
        pendingFunctionWorkItem?.cancel()
        pendingFunctionWorkItem = nil

        for hotKeyRef in hotKeyRefs {
            UnregisterEventHotKey(hotKeyRef)
        }
        hotKeyRefs.removeAll()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }

        functionKeyEventTap?.invalidate()
        functionKeyEventTap = nil

        handler = nil
        functionMappings.removeAll()
        lastModifierFlags = []
        functionComboTriggered = false
        functionDownAt = nil
        activeFunctionInvocation = nil
        carbonDownAt.removeAll()
    }

    deinit {
        unregister()
    }

    private func installCarbonHandlerIfNeeded() throws {
        guard eventHandlerRef == nil else {
            return
        }

        var eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            ),
        ]

        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else {
                    return noErr
                }

                let center = Unmanaged<MacGlobalHotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )

                let invocation: MacHotKeyInvocation?
                switch hotKeyID.id {
                case 1:
                    invocation = .capture
                case 2:
                    invocation = .translate
                case 3:
                    invocation = .command
                default:
                    invocation = nil
                }
                guard let invocation else { return noErr }

                let kind = GetEventKind(event)
                if kind == UInt32(kEventHotKeyPressed) {
                    center.carbonDownAt[hotKeyID.id] = Date()
                    center.handler?(.press(invocation))
                } else if kind == UInt32(kEventHotKeyReleased) {
                    let held = center.carbonDownAt.removeValue(forKey: hotKeyID.id)
                        .map { Date().timeIntervalSince($0) } ?? 0
                    center.handler?(.release(invocation, heldDuration: held))
                }
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            selfPointer,
            &eventHandlerRef
        )

        guard installStatus == noErr else {
            throw HotKeyError.installHandlerFailed(installStatus)
        }
    }

    private func registerCarbonHotKey(_ preset: MacHotKeyPreset, id: UInt32) throws {
        guard let registration = preset.carbonRegistration else {
            return
        }

        let hotKeyID = EventHotKeyID(
            signature: OSType(UInt32(ascii: "VLRA")),
            id: id
        )
        var hotKeyRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            registration.keyCode,
            registration.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        guard registerStatus == noErr, let hotKeyRef else {
            unregister()
            throw HotKeyError.registerFailed(registerStatus)
        }

        hotKeyRefs.append(hotKeyRef)
    }

    private func installFunctionKeyEventTap() {
        functionKeyEventTap = MacFunctionKeyEventTap { [weak self] event in
            self?.handleModifierEvent(event) ?? false
        }
    }

    /// Whether Velora claims the physical Fn key end-to-end. Only true when a
    /// bare Fn press is actually mapped to something — if the user only wired
    /// up Fn⇧, a lone Fn tap is left untouched so macOS's own input-source
    /// switch keeps working exactly as before.
    private var ownsFunctionKey: Bool {
        functionMappings[.function] != nil
    }

    /// - Returns: `true` if the tap should swallow this event (prevent it
    ///   from reaching the focused app or the system's default Fn handling).
    private func handleModifierEvent(_ event: CGEvent) -> Bool {
        let flags = event.flags.intersection([.maskSecondaryFn, .maskShift, .maskAlternate])
        let functionWasDown = lastModifierFlags.contains(.maskSecondaryFn)
        let functionIsDown = flags.contains(.maskSecondaryFn)
        let shiftWasDown = lastModifierFlags.contains(.maskShift)
        let shiftIsDown = flags.contains(.maskShift)
        let optionWasDown = lastModifierFlags.contains(.maskAlternate)
        let optionIsDown = flags.contains(.maskAlternate)

        defer {
            lastModifierFlags = flags
        }

        if functionIsDown && !functionWasDown {
            functionComboTriggered = false
            functionDownAt = Date()
            activeFunctionInvocation = nil
            if shiftIsDown {
                pendingFunctionWorkItem?.cancel()
                pendingFunctionWorkItem = nil
                fireFunctionPreset(.functionShift)
            } else if optionIsDown {
                pendingFunctionWorkItem?.cancel()
                pendingFunctionWorkItem = nil
                fireFunctionPreset(.functionOption)
            } else {
                scheduleOrFireBareFunction()
            }
            return ownsFunctionKey
        }

        if functionIsDown && shiftIsDown && !shiftWasDown {
            pendingFunctionWorkItem?.cancel()
            pendingFunctionWorkItem = nil
            fireFunctionPreset(.functionShift)
            return ownsFunctionKey
        }

        if functionIsDown && optionIsDown && !optionWasDown {
            pendingFunctionWorkItem?.cancel()
            pendingFunctionWorkItem = nil
            fireFunctionPreset(.functionOption)
            return ownsFunctionKey
        }

        if !functionIsDown && functionWasDown {
            let heldDuration = functionDownAt.map { Date().timeIntervalSince($0) } ?? 0
            functionDownAt = nil
            if pendingFunctionWorkItem != nil && !functionComboTriggered {
                // Quick tap released before the 140ms combo disambiguation
                // window: fire immediately as a short tap (hands-free toggle).
                pendingFunctionWorkItem?.cancel()
                pendingFunctionWorkItem = nil
                fireFunctionPreset(.function)
                if let invocation = activeFunctionInvocation {
                    handler?(.release(invocation, heldDuration: heldDuration))
                }
            } else if let invocation = activeFunctionInvocation {
                handler?(.release(invocation, heldDuration: heldDuration))
            }
            activeFunctionInvocation = nil
            functionComboTriggered = false
            return ownsFunctionKey
        }

        return false
    }

    private func scheduleOrFireBareFunction() {
        guard functionMappings[.function] != nil else {
            return
        }

        let hasCombo = functionMappings[.functionShift] != nil || functionMappings[.functionOption] != nil
        if !hasCombo || prefersImmediateBareFunction?() == true {
            fireFunctionPreset(.function)
            return
        }

        pendingFunctionWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.functionComboTriggered else {
                return
            }
            self.pendingFunctionWorkItem = nil
            self.fireFunctionPreset(.function)
        }
        pendingFunctionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(140), execute: workItem)
    }

    private func fireFunctionPreset(_ preset: MacHotKeyPreset) {
        guard !functionComboTriggered,
              let invocation = functionMappings[preset] else {
            return
        }

        functionComboTriggered = true
        activeFunctionInvocation = invocation
        handler?(.press(invocation))
    }
}

private extension UInt32 {
    init(ascii string: String) {
        self = string.utf8.reduce(0) { partial, byte in
            (partial << 8) + UInt32(byte)
        }
    }
}

