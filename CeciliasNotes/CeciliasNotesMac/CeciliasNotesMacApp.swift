import SwiftData
import SwiftUI

@main
struct CeciliasNotesMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @StateObject private var storageService = StorageService.shared
    @StateObject private var cloudSync = CloudSyncManager()
    @StateObject private var themeManager = ThemeManager()
    @StateObject private var deepLink = DeepLinkRouter()
    @StateObject private var libraryVM = LibraryViewModel()
    @State private var showOnboarding: Bool

    init() {
        #if DEBUG
        CloudSchemaTool.runIfRequested()
        #endif
        PersonalIdentity.startCloudSync()
        // Uses the name from the user's other device, if there is one.
        PersonalIdentity.adoptCloudName()
        _showOnboarding = State(initialValue: !UserDefaults.standard.bool(forKey: PersonalIdentity.onboardingCompletedKey))
        // Start MultipeerSyncService at app init so the Mac begins
        // advertising / browsing the `_cn-sync._tcp` service the
        // moment the app launches (matching the iPad behaviour in
        // `CeciliasNotesApp.swift`). No-op when the user hasn't
        // opted in from Settings → cloud; safe to reference the
        // singleton unconditionally because construction is cheap
        // and idempotent. Requires the network.client +
        // network.server entitlements and the `NSBonjourServices`
        // Info.plist declaration that live alongside this target.
        _ = MultipeerSyncService.shared
        #if DEBUG
        // Real-radio comms test (Scripts/comms-e2e.sh --mac); inert
        // without the -CNComms* launch args.
        CommsTestHarness.startIfRequested()
        #endif
    }

    @ViewBuilder private var macContent: some View {
        let _ = storageService
        if let problem = StorageService.launchProblem {
            StorageProblemView(problem: problem)
        } else {
            MacRootView(showOnboarding: $showOnboarding)
        }
    }

    var body: some Scene {
        // One window only: every copy would show the same notebook.
        Window("Cecilia's Notes", id: MacWindowFocus.librarySceneID) {
            macContent
                .lowStorageBanner()
                .background(MacWindowTag(identifier: "library-main"))
                .environmentObject(storageService)
                .environmentObject(cloudSync)
                .environmentObject(themeManager)
                .environmentObject(deepLink)
                .environmentObject(libraryVM)
                .environment(\.theme, themeManager.current)
                .preferredColorScheme(
                    themeManager.current.interfaceStyle == .dark ? .dark : .light
                )
                .modelContainer(storageService.container)
                .frame(minWidth: 960, minHeight: 640)
                .background(MacSettingsBridge())
                .onOpenURL { url in
                    NSApp.activate(ignoringOtherApps: true)
                    deepLink.handle(url)
                }
        }
        .windowStyle(.titleBar)
        .commands {
            MacAppCommands()
        }

        WindowGroup(id: "notebook-editor", for: UUID.self) { $notebookID in
            if let notebookID {
                MacNotebookEditorWindow(notebookID: notebookID)
                    .environmentObject(libraryVM)
                    .environmentObject(storageService)
                    .environmentObject(cloudSync)
                    .environmentObject(themeManager)
                    .environmentObject(deepLink)
                    .environment(\.theme, themeManager.current)
                    .preferredColorScheme(
                        themeManager.current.interfaceStyle == .dark ? .dark : .light
                    )
                    .modelContainer(storageService.container)
                    .background(MacSettingsBridge())
            }
        }
        .defaultSize(width: 960, height: 700)

        Settings {
            MacSettingsView()
                .environmentObject(storageService)
                .environmentObject(cloudSync)
                .environmentObject(themeManager)
                .environment(\.theme, themeManager.current)
        }
    }
}
