import Combine
import AppKit
import SwiftUI

/// The global Quick Access shortcut as the App layer last registered it, and the recorder
/// that captures a new one.
@MainActor
final class QuickAccessShortcutStatus: ObservableObject {
    /// Why the shortcut is not active (taken by another app, rejected by the system).
    @Published var failure: String?
    /// While the recorder listens, the registered shortcut is paused so pressing the same
    /// keys records them instead of opening Quick Access.
    @Published private(set) var isRecording = false
    @Published private(set) var hint: String?

    private var monitor: Any?
    private var recordingWindow: Int?
    private var onRecord: ((HotKeyShortcut) -> Void)?

    func startRecording(onRecord: @escaping (HotKeyShortcut) -> Void) {
        stopRecording()
        self.onRecord = onRecord
        hint = "Press a key with ⌘, ⌥ or ⌃. Press Esc to cancel."
        isRecording = true
        recordingWindow = NSApp.keyWindow?.windowNumber
        // A local monitor sees keys only while a VaultPass window is key, which is exactly
        // while the user is recording; no Accessibility permission is involved.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = Int(event.keyCode)
            let flags = event.modifierFlags
            let window = event.windowNumber
            // Local monitors run on the main thread.
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                // Typing in another VaultPass window ends the recording instead of being swallowed.
                if let recording = self.recordingWindow, recording != window { self.stopRecording(); return false }
                self.handle(ShortcutRecording.outcome(keyCode: keyCode, flags: flags))
                return true
            }
            return consumed ? nil : event
        }
    }

    func handle(_ outcome: ShortcutRecording.Outcome) {
        switch outcome {
        case .cancel:
            stopRecording()
        case .record(let shortcut):
            let onRecord = onRecord
            stopRecording()
            onRecord?(shortcut)
        case .needsModifier:
            hint = "Include ⌘, ⌥ or ⌃ so the shortcut does not interfere with typing."
        }
    }

    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recordingWindow = nil
        onRecord = nil
        hint = nil
        if isRecording { isRecording = false }
    }
}

/// Converts AppKit modifier flags to the Carbon mask stored in settings.
nonisolated enum ShortcutRecording {
    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        var mask = 0
        if flags.contains(.command) { mask |= HotKeyShortcut.Modifier.command }
        if flags.contains(.shift) { mask |= HotKeyShortcut.Modifier.shift }
        if flags.contains(.option) { mask |= HotKeyShortcut.Modifier.option }
        if flags.contains(.control) { mask |= HotKeyShortcut.Modifier.control }
        return mask
    }

    enum Outcome: Equatable {
        case cancel
        case record(HotKeyShortcut)
        /// Keep listening and explain what is missing.
        case needsModifier
    }

    static let escapeKeyCode = 53

    static func outcome(keyCode: Int, flags: NSEvent.ModifierFlags) -> Outcome {
        let modifiers = carbonModifiers(flags)
        if keyCode == escapeKeyCode && modifiers == 0 { return .cancel }
        let shortcut = HotKeyShortcut(keyCode: keyCode, modifiers: modifiers)
        return shortcut.isValid ? .record(shortcut) : .needsModifier
    }
}

struct QuickAccessShortcutSection: View {
    @ObservedObject var viewModel: SettingsSyncViewModel
    @ObservedObject var status: QuickAccessShortcutStatus

    private var shortcut: HotKeyShortcut { viewModel.settings.quickAccessShortcut }

    var body: some View {
        Section {
            Toggle("Open Quick Access with a keyboard shortcut", isOn: Binding(
                get: { viewModel.settings.quickAccessShortcutEnabled },
                set: { enabled in stopRecording(); viewModel.edit { $0.quickAccessShortcutEnabled = enabled } }
            ))
            if viewModel.settings.quickAccessShortcutEnabled {
                LabeledContent("Shortcut") {
                    HStack {
                        Button(status.isRecording ? "Type Shortcut…" : shortcut.displayName) {
                            status.isRecording ? stopRecording() : startRecording()
                        }
                        // Prominent while recording, so the state the keys go to is visible.
                        .modifier(FloatingActionStyle(prominent: status.isRecording))
                        .accessibilityLabel("Quick Access shortcut")
                        .accessibilityValue(status.isRecording ? "Recording" : shortcut.displayName)
                        .accessibilityHint(status.isRecording
                            ? "Press the new key combination, or Escape to cancel."
                            : "Press to record a new key combination.")
                        Button("Reset") {
                            stopRecording()
                            viewModel.edit {
                                $0.quickAccessKeyCode = HotKeyShortcut.defaultShortcut.keyCode
                                $0.quickAccessModifiers = HotKeyShortcut.defaultShortcut.modifiers
                            }
                        }
                        .modifier(FloatingActionStyle())
                        .disabled(shortcut == HotKeyShortcut.defaultShortcut)
                        .accessibilityLabel("Reset to \(HotKeyShortcut.defaultShortcut.displayName)")
                    }
                }
                if let hint = status.hint { Text(hint).foregroundStyle(.secondary) }
                if let failure = status.failure { InlineNotice(message: failure, isError: true) }
            }
        } header: {
            Text("Quick Access")
        } footer: {
            Text("Works from any app. When VaultPass is locked, the shortcut shows the unlock screen, never vault items.")
        }
        .onDisappear(perform: stopRecording)
    }

    private func startRecording() {
        status.startRecording { recorded in
            viewModel.edit {
                $0.quickAccessKeyCode = recorded.keyCode
                $0.quickAccessModifiers = recorded.modifiers
            }
        }
    }

    private func stopRecording() { status.stopRecording() }
}

#if DEBUG
#Preview("General", traits: .fixedLayout(width: 880, height: 680)) {
    CanvasPreview { data in
        data.settings(.general)
    }
}
#endif
