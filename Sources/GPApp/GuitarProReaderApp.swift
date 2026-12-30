import SwiftUI

extension Notification.Name {
    static let openScoreRequest = Notification.Name("openScoreRequest")
    static let saveGpRequest = Notification.Name("saveGpRequest")
    static let exportMidiRequest = Notification.Name("exportMidiRequest")
}

#if os(macOS)
/// Closing the (only) window quits the app instead of leaving it
/// resident in the Dock (user requirement). Playback is stopped
/// first so audio does not outlive the window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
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
        WindowGroup {
            ContentView(store: store)
                .environmentObject(store.language)
                #if os(macOS)
                .onAppear {
                    let store = store
                    appDelegate.onTerminate = {
                        store.saveCurrentState()
                        store.stopPlayback()
                    }
                }
                #endif
                .preferredColorScheme(.dark)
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
        }
    }
}
