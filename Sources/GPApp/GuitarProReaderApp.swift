import SwiftUI

extension Notification.Name {
    static let openScoreRequest = Notification.Name("openScoreRequest")
    static let saveGpRequest = Notification.Name("saveGpRequest")
    /// Posted by ContentView when a .gp save panel finishes;
    /// object is an NSNumber Bool (true = saved). The close/quit
    /// prompt below waits on this so "Save and Close" runs the
    /// existing save flow instead of a second one.
    static let saveGpFinished = Notification.Name("saveGpFinished")
    static let exportMidiRequest = Notification.Name("exportMidiRequest")
}

#if os(macOS)
/// Closing the (only) window quits the app instead of leaving it
/// resident in the Dock (user requirement). Playback is stopped
/// first so audio does not outlive the window.
///
/// Unsaved changes (DocumentStore.isDirty) prompt on both paths
/// that can end the session: the window's close button
/// (windowShouldClose, intercepted before the window is gone so
/// Cancel can keep it) and Quit / Cmd+Q
/// (applicationShouldTerminate). With no changes both proceed
/// immediately, as before. The prompt offers Save and Close
/// (existing .gp save panel; cancelling or failing that panel
/// aborts the close/quit), Close Without Saving, and Cancel.
final class AppDelegate: NSObject, NSApplicationDelegate,
                         NSWindowDelegate {
    var onTerminate: (() -> Void)?
    /// Wired from the App scene once the store exists.
    var isDirty: (() -> Bool)?
    var localized: ((LKey) -> String)?

    /// The SwiftUI score window; plugin windows keep their own
    /// delegate and are never intercepted.
    private weak var mainWindow: NSWindow?
    /// SwiftUI's own window delegate, preserved and forwarded to
    /// for everything except the close decision.
    private weak var previousWindowDelegate: NSWindowDelegate?
    /// User already chose Save / Don't Save for this close, so the
    /// window-close -> terminate sequence does not prompt twice.
    private var closeApproved = false
    /// Prompt (or the save panel it launched) is on screen.
    private var promptInFlight = false
    private var saveObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The SwiftUI window may not exist yet during launch;
        // attach once it becomes main, and also try right away.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameMain(_:)),
            name: NSWindow.didBecomeMainNotification, object: nil)
        DispatchQueue.main.async { [weak self] in
            self?.attachToMainWindow()
        }
    }

    @objc private func windowBecameMain(_ notification: Notification) {
        attachToMainWindow()
    }

    /// Install as the main window's delegate (once). Candidates
    /// are titled, closable, miniaturizable windows that are not
    /// panels or sheets — that excludes plugin windows (no
    /// miniaturize button, own delegate) and file panels.
    func attachToMainWindow() {
        if let window = mainWindow {
            // SwiftUI may (re)install its own delegate after we
            // attached; take the close decision back, forwarding
            // everything else to whoever it installed.
            if window.delegate !== self {
                previousWindowDelegate = window.delegate
                window.delegate = self
            }
            return
        }
        let candidate = NSApp.windows.first { window in
            !(window is NSPanel)
                && window.sheetParent == nil
                && window.styleMask.contains(.titled)
                && window.styleMask.contains(.closable)
                && window.styleMask.contains(.miniaturizable)
        }
        guard let window = candidate else { return }
        mainWindow = window
        if window.delegate !== self {
            previousWindowDelegate = window.delegate
            window.delegate = self
        }
    }

    // Forward window-delegate callbacks we do not implement to
    // SwiftUI's delegate so replacing it changes nothing else.
    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector)
            || (previousWindowDelegate?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let previous = previousWindowDelegate,
           previous.responds(to: aSelector) {
            return previous
        }
        return super.forwardingTarget(for: aSelector)
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(
        _ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !closeApproved, isDirty?() ?? false else {
            return .terminateNow
        }
        // A prompt/save panel from the window-close path is
        // already deciding; don't stack a second one.
        guard !promptInFlight else { return .terminateCancel }
        promptInFlight = true
        presentUnsavedPrompt { [weak self] proceed in
            self?.promptInFlight = false
            if proceed { self?.closeApproved = true }
            NSApp.reply(toApplicationShouldTerminate: proceed)
        }
        return .terminateLater
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow else {
            return previousWindowDelegate?.windowShouldClose?(sender)
                ?? true
        }
        guard !closeApproved, isDirty?() ?? false else {
            return previousWindowDelegate?.windowShouldClose?(sender)
                ?? true
        }
        // Prompt or its save panel already up (or another sheet):
        // keep the window until that resolves.
        guard !promptInFlight, sender.attachedSheet == nil else {
            return false
        }
        promptInFlight = true
        presentUnsavedPrompt { [weak self, weak sender] proceed in
            self?.promptInFlight = false
            guard proceed, let self, let sender else { return }
            // Approved: closing the last window terminates the
            // app, and closeApproved stops a second prompt there.
            self.closeApproved = true
            sender.close()
            // If the app somehow stays alive (another window was
            // open), a later quit must prompt again.
            DispatchQueue.main.async { [weak self] in
                self?.closeApproved = false
            }
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }

    /// Three-way prompt. `finish(true)` means close/quit may
    /// proceed (saved, or discard chosen); `finish(false)` means
    /// stay (Cancel, or the save panel was cancelled/failed).
    private func presentUnsavedPrompt(
        finish: @escaping (Bool) -> Void) {
        let text = localized ?? { $0.rawValue }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text(.unsavedChangesTitle)
        alert.informativeText = text(.unsavedChangesMessage)
        // Standard document-alert order: Save (default, rightmost),
        // Cancel, Don't Save (leftmost).
        alert.addButton(withTitle: text(.saveAndClose))
        alert.addButton(withTitle: text(.cancel))
        alert.addButton(withTitle: text(.closeWithoutSaving))
        // Esc must cancel even when the button title is localized.
        alert.buttons[1].keyEquivalent = "\u{1b}"

        let handle: (NSApplication.ModalResponse) -> Void = {
            [weak self] response in
            guard let self else { finish(false); return }
            switch response {
            case .alertFirstButtonReturn:
                self.saveThenFinish(finish)
            case .alertThirdButtonReturn:
                finish(true)
            default:
                finish(false)
            }
        }
        if let window = mainWindow, window.isVisible,
           window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            // Quit with a sheet already up (e.g. the save panel):
            // app-modal so the choice is still reachable.
            handle(alert.runModal())
        }
    }

    /// Run the existing .gp save flow and finish only if it saved.
    private func saveThenFinish(_ finish: @escaping (Bool) -> Void) {
        if let saveObserver {
            NotificationCenter.default.removeObserver(saveObserver)
        }
        saveObserver = NotificationCenter.default.addObserver(
            forName: .saveGpFinished, object: nil, queue: .main) {
            [weak self] notification in
            if let observer = self?.saveObserver {
                NotificationCenter.default.removeObserver(observer)
                self?.saveObserver = nil
            }
            let saved = (notification.object as? NSNumber)?.boolValue
                ?? false
            finish(saved)
        }
        NotificationCenter.default.post(name: .saveGpRequest,
                                        object: nil)
    }
}
#endif

@main
struct GuitarProReaderApp: App {
    @StateObject private var store = DocumentStore()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self)
    private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup("InstPro") {
            ContentView(store: store)
                .environmentObject(store.language)
                // Interface font scale from Settings (appearance);
                // dark appearance stays fixed below.
                .dynamicTypeSize(store.uiDynamicTypeSize)
                #if os(macOS)
                .onAppear {
                    let store = store
                    appDelegate.onTerminate = {
                        store.saveCurrentState()
                        store.stopPlayback()
                    }
                    appDelegate.isDirty = { store.isDirty }
                    appDelegate.localized = { store.language.t($0) }
                    appDelegate.attachToMainWindow()
                }
                #endif
                .preferredColorScheme(.dark)
                // Global orange tint: every system control
                // (Slider/Toggle/segmented Picker/Menu/Progress)
                // inherits this instead of the system blue accent.
                .tint(Theme.accentOrange)
                .onOpenURL { url in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                    if let data = try? Data(contentsOf: url) {
                        store.open(data: data,
                                   filename: url.lastPathComponent)
                    }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        #endif
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(store.language.t(.openScore)) {
                    NotificationCenter.default.post(
                        name: .openScoreRequest, object: nil)
                }
                .keyboardShortcut("o", modifiers: .command)
                Button(store.language.t(.loadDemo)) {
                    store.newDemo()
                }
            }
            CommandGroup(replacing: .saveItem) {
                Button(store.language.t(.saveGp)) {
                    NotificationCenter.default.post(
                        name: .saveGpRequest, object: nil)
                }
                .keyboardShortcut("s", modifiers: .command)
                Button(store.language.t(.exportMidi)) {
                    NotificationCenter.default.post(
                        name: .exportMidiRequest, object: nil)
                }
            }
            CommandGroup(replacing: .undoRedo) {
                Button(store.language.t(.undo)) { store.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!store.canUndo)
                Button(store.language.t(.redo)) { store.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!store.canRedo)
            }
            // Playback / score-edit commands were keyboard-only
            // and undiscoverable. Shortcuts are shown in the
            // titles instead of registered as menu key
            // equivalents: Space / L / arrows / Cmd+C/V/X must
            // stay with text fields while editing text (the
            // key monitor already guards that), and a menu
            // equivalent would steal them.
            CommandMenu(store.language.t(.menuPlayback)) {
                Button(store.language.t(.play) + "/"
                       + store.language.t(.pause) + " (Space)") {
                    store.togglePlay()
                }
                .disabled(!store.canPlayOrExport)
                Button(store.language.t(.previousMeasure)
                       + " (←)") { store.jumpMeasure(by: -1) }
                Button(store.language.t(.nextMeasure)
                       + " (→)") { store.jumpMeasure(by: 1) }
                Button(store.language.t(.loop) + " (L)") {
                    store.loopEnabled.toggle()
                }
                Button(store.language.t(.focusMode)
                       + " (⇧⌘F)") { store.focusMode.toggle() }
            }
            CommandMenu(store.language.t(.menuEditScore)) {
                Button(store.language.t(.copySelection)
                       + " (⌘C)") { store.copySelection() }
                Button(store.language.t(.cutSelection)
                       + " (⌘X)") { store.cutSelection() }
                Button(store.language.t(.pasteSelection)
                       + " (⌘V)") { store.pasteSelection() }
                Button(store.language.t(.duplicateMeasure)
                       + " (⌘D)") {
                    store.duplicateSelectedMeasure()
                }
                Button(store.language.t(.quantize) + " (Q)") {
                    store.quantizeSelection(grid: .eighth)
                }
                Button(store.language.t(.deleteNote)
                       + " (⌫)") { store.deleteSelectedNote() }
            }
        }
    }
}
