import AppKit
import SwiftUI

@MainActor
final class ShelfAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (@MainActor () -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct ShelfApp: App {
    @NSApplicationDelegateAdaptor(ShelfAppDelegate.self) private var appDelegate
    @State private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup("shelf") {
            ContentView(viewModel: viewModel)
                .frame(minWidth: 940, minHeight: 580)
                .task {
                    let currentViewModel = viewModel
                    appDelegate.onWillTerminate = { [weak currentViewModel] in
                        currentViewModel?.releaseSecurityScopes()
                    }
                    await viewModel.bootstrap()
                }
        }

        Settings {
            SettingsView(viewModel: viewModel)
        }
    }
}
