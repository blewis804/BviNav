import SwiftUI
import MWDATCore

@main
struct BviNavApp: App {
    @StateObject private var cameraManager: CameraManager
    @StateObject private var arbiter: NavigationArbiter
    @StateObject private var routeManager: RouteManager

    init() {
        do {
            try Wearables.configure()
        } catch {
            print("Wearables.configure() error: \(error.localizedDescription)")
            CameraManager.configurationError = error.localizedDescription
        }

        let camera = CameraManager()
        let arb = NavigationArbiter()
        let route = RouteManager()

        self._cameraManager = StateObject(wrappedValue: camera)
        self._arbiter = StateObject(wrappedValue: arb)
        self._routeManager = StateObject(wrappedValue: route)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                cameraManager: cameraManager,
                arbiter: arbiter,
                routeManager: routeManager
            )
            .onOpenURL { url in
                Task {
                    do {
                        _ = try await Wearables.shared.handleUrl(url)
                        await cameraManager.onRegistrationOrPermissionGranted()
                    } catch {
                        print("Wearables.handleUrl error: \(error.localizedDescription)")
                    }
                }
            }
        }
    }
}
