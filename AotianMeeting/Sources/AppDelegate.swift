import UIKit
import SwiftUI

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let store = AppStore()

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.backgroundColor = UIColor(T.bg)
        window.rootViewController = UIHostingController(rootView: RootView().environmentObject(store))
        window.makeKeyAndVisible()
        self.window = window

        return true
    }
}
