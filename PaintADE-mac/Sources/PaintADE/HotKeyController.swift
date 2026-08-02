import AppKit
import Carbon

/// Global hotkey via Carbon RegisterEventHotKey — the ONLY permission-free
/// global hotkey on macOS 26 (NSEvent global monitors and CGEvent taps need
/// Accessibility for key events).
///
/// The macOS 26 SDK removed the hotkey function declarations, but the symbols
/// still export from HIToolbox — hence the @_silgen_name self-declarations.
/// THE SIX-ARG FORM IS LOAD-BEARING: omitting GetEventDispatcherTarget() and
/// the 0 options returns paramErr(-50) from Swift and segfaults from C
/// (behind the "hotkeys broken on Tahoe" reports).
private struct EventHotKeyID {
    var signature: UInt32
    var id: UInt32
}

@_silgen_name("RegisterEventHotKey")
private func RegisterEventHotKey(
    _ keyCode: UInt32,
    _ modifiers: UInt32,
    _ hotKeyID: EventHotKeyID,
    _ inTarget: OpaquePointer?,
    _ inOptions: UInt32,
    _ outRef: UnsafeMutablePointer<OpaquePointer?>
) -> Int32

@_silgen_name("UnregisterEventHotKey")
private func UnregisterEventHotKey(_ inRef: OpaquePointer?) -> Int32

@_silgen_name("GetEventDispatcherTarget")
private func GetEventDispatcherTarget() -> OpaquePointer?

@_silgen_name("GetApplicationEventTarget")
private func GetApplicationEventTarget() -> OpaquePointer?

@_silgen_name("GetEventParameter")
private func GetEventParameter(
    _ inEvent: OpaquePointer?,
    _ inName: UInt32,
    _ inDesiredType: UInt32,
    _ outActualType: UnsafeMutablePointer<UInt32>?,
    _ inBufferSize: UInt32,
    _ outActualSize: UnsafeMutablePointer<UInt32>?,
    _ outData: UnsafeMutableRawPointer?
) -> Int32

@_silgen_name("InstallEventHandler")
private func InstallEventHandler(
    _ inTarget: OpaquePointer?,
    _ inHandler: @convention(c) (OpaquePointer?, OpaquePointer?, UnsafeMutableRawPointer?) -> Int32,
    _ inNumTypes: UInt, // ItemCount = unsigned long (8 bytes on LP64)
    _ inList: UnsafePointer<EventTypeSpec>,
    _ inUserData: UnsafeMutableRawPointer?,
    _ outRef: UnsafeMutablePointer<OpaquePointer?>
) -> Int32

@_silgen_name("RemoveEventHandler")
private func RemoveEventHandler(_ inRef: OpaquePointer?) -> Int32

private func hotKeyHandler(_ nextHandler: OpaquePointer?, _ event: OpaquePointer?, _ userData: UnsafeMutableRawPointer?) -> Int32 {
    if let userData {
        let controller = Unmanaged<HotKeyController>.fromOpaque(userData).takeUnretainedValue()
        var hotKeyID = EventHotKeyID(signature: 0, id: 0)
        let status = withUnsafeMutablePointer(to: &hotKeyID) { idPointer in
            GetEventParameter(
                event,
                UInt32(kEventParamDirectObject),
                UInt32(typeEventHotKeyID),
                nil,
                UInt32(MemoryLayout<EventHotKeyID>.size),
                nil,
                UnsafeMutableRawPointer(idPointer)
            )
        }
        let callback: (() -> Void)?
        if status == 0 && hotKeyID.id == 3 {
            callback = controller.onVoiceFire
        } else {
            callback = controller.onFire
        }
        DispatchQueue.main.async { callback?() }
    }
    return 0 // noErr
}

final class HotKeyController {
    var onFire: (() -> Void)?
    var onVoiceFire: (() -> Void)?
    private(set) var registeredCombo = "none"
    private(set) var registeredVoiceCombo = "none"
    private var hotKeyRef: OpaquePointer?
    private var voiceHotKeyRef: OpaquePointer?
    private var handlerRef: OpaquePointer?

    /// Must be created under NSApp.run() (applicationDidFinishLaunching).
    init() {
        install()
    }

    private func install() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = withUnsafePointer(to: &spec) { specPtr in
            InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, UInt(1), specPtr, userData, &handlerRef)
        }
        guard installStatus == 0 else {
            NSLog("[HotKey] InstallEventHandler failed: \(installStatus)")
            return
        }

        // Default: Option+Space (verified free on 26.5; Alfred/Raycast
        // convention; never Option/Shift-only combos — rejected since macOS 15).
        let signature = EventHotKeyID(signature: 0x50544143 /* 'PTAC' */, id: 1)
        let status = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            signature,
            GetEventDispatcherTarget(),
            0,
            &hotKeyRef
        )
        if status == 0 {
            registeredCombo = "⌥Space"
        } else {
            // Fallback: Control+Option+Shift+K (verified registering with status 0).
            let fallbackID = EventHotKeyID(signature: 0x50544143, id: 2)
            var fallbackRef: OpaquePointer?
            let fallbackStatus = RegisterEventHotKey(
                UInt32(kVK_ANSI_K),
                UInt32(optionKey | controlKey | shiftKey),
                fallbackID,
                GetEventDispatcherTarget(),
                0,
                &fallbackRef
            )
            if fallbackStatus == 0 {
                hotKeyRef = fallbackRef
                registeredCombo = "⌃⌥⇧K"
                NSLog("[HotKey] ⌥Space unavailable (\(status)) — registered fallback \(registeredCombo)")
            } else {
                NSLog("[HotKey] both combos failed (\(status)/\(fallbackStatus))")
            }
        }
        NSLog("[HotKey] registered: \(registeredCombo)")

        // Voice toggle: a separate Carbon registration keeps it available
        // while another app (or a terminal) has focus.
        let voiceID = EventHotKeyID(signature: 0x50544143, id: 3)
        let voiceStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(optionKey | cmdKey),
            voiceID,
            GetEventDispatcherTarget(),
            0,
            &voiceHotKeyRef
        )
        if voiceStatus == 0 {
            registeredVoiceCombo = "⌥⌘V"
            NSLog("[HotKey] voice registered: \(registeredVoiceCombo)")
        } else {
            NSLog("[HotKey] voice registration failed: \(voiceStatus)")
        }
    }

    deinit {
        // Removal must precede deallocation so the unretained userData
        // pointer in the handler can never dangle.
        if let handlerRef {
            _ = RemoveEventHandler(handlerRef)
        }
        if let hotKeyRef {
            _ = UnregisterEventHotKey(hotKeyRef)
        }
        if let voiceHotKeyRef {
            _ = UnregisterEventHotKey(voiceHotKeyRef)
        }
    }
}
