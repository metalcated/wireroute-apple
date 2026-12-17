// SPDX-License-Identifier: MIT
// Copyright © 2018-2023 WireGuard LLC. All Rights Reserved.

import UIKit

@main
@MainActor
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Logger.configureGlobal(tagged: "APP", withFilePath: FileManager.logFileURL?.path)
        WireRouteAppearance.applyStoredPreference()
        return true
    }
}

@MainActor
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var mainVC: MainViewController? { window?.rootViewController as? MainViewController }
    private static let restorationType = "com.gnet.wireroute.navigation"

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.overrideUserInterfaceStyle = WireRouteAppearance.preferredUserInterfaceStyle
        window.backgroundColor = WireRouteAppearance.background
        window.tintColor = WireRouteAppearance.signalBlue
        self.window = window

        let mainVC = MainViewController()
        window.rootViewController = mainVC
        window.makeKeyAndVisible()

        // An explicit launch action takes precedence over restoring the last screen.
        if !connectionOptions.urlContexts.isEmpty {
            openFiles(connectionOptions.urlContexts)
        } else if let shortcut = connectionOptions.shortcutItem {
            _ = performShortcut(shortcut)
        } else if let activity = session.stateRestorationActivity, activity.activityType == Self.restorationType, restoresNavigation {
            if let tab = activity.userInfo?["tab"] as? Int, mainVC.viewControllers?.indices.contains(tab) == true {
                mainVC.selectedIndex = tab
            }
            if let name = activity.userInfo?["tunnel"] as? String {
                mainVC.showTunnelDetailForTunnel(named: name, animated: false, shouldToggleStatus: false)
            }
        }
    }

    func applyAppearance(_ appearance: WireRouteAppearanceStyle) {
        guard appearance != WireRouteAppearance.style, let window else { return }

        let selectedTab = mainVC?.selectedIndex ?? 0
        let tunnelsManager = mainVC?.tunnelsManager
        WireRouteAppearance.apply(appearance)
        window.overrideUserInterfaceStyle = WireRouteAppearance.preferredUserInterfaceStyle
        window.backgroundColor = WireRouteAppearance.background
        window.tintColor = WireRouteAppearance.signalBlue

        let replacement = MainViewController(tunnelsManager: tunnelsManager)
        replacement.selectedIndex = selectedTab
        window.rootViewController = replacement
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        openFiles(URLContexts)
    }

    private func openFiles(_ contexts: Set<UIOpenURLContext>) {
        // The app declares LSSupportsOpeningDocumentsInPlace = NO. Only hand
        // disposable copies to the importer, which removes them after import.
        let urls = contexts.filter { $0.url.isFileURL && !$0.options.openInPlace }.map(\.url)
        guard !urls.isEmpty else { return }
        mainVC?.importFromDisposableFiles(urls: urls)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        mainVC?.refreshTunnelConnectionStatuses()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        guard let allTunnelNames = mainVC?.allTunnelNames() else { return }
        UIApplication.shared.shortcutItems = QuickActionItem.createItems(allTunnelNames: allTunnelNames)
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(performShortcut(shortcutItem))
    }

    private func performShortcut(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        guard shortcutItem.type == QuickActionItem.type, let mainVC else { return false }
        mainVC.showTunnelDetailForTunnel(named: shortcutItem.localizedTitle, animated: false, shouldToggleStatus: true)
        return true
    }

    private var restoresNavigation: Bool {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--app-store-screenshots") {
            return false
        }
#endif
        return true
    }

    func stateRestorationActivity(for scene: UIScene) -> NSUserActivity? {
        guard restoresNavigation, let mainVC else { return nil }
        let activity = NSUserActivity(activityType: Self.restorationType)
        activity.isEligibleForHandoff = false
        activity.userInfo = ["tab": mainVC.selectedIndex]
        if let name = mainVC.displayedTunnelName {
            activity.addUserInfoEntries(from: ["tunnel": name])
        }
        return activity
    }
}
