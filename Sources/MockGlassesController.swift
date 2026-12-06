import Foundation
import MWDATCore
import MWDATMockDevice

@MainActor
final class MockGlassesController: ObservableObject {
    @Published var isMockActive: Bool = false
    @Published var statusMessage: String = "Hardware Mode"

    private var mockGlasses: MockGlasses?

    func startSimulatedWorld(videoURL: URL, onReady: () -> Void) async {
        let config = MockDeviceKitConfig(initiallyRegistered: true, initialPermissionsGranted: true)
        MockDeviceKit.shared.enable(config: config)

        do {
            let glasses = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
            glasses.powerOn()
            glasses.unfold()
            glasses.don()
            self.mockGlasses = glasses

            glasses.services.camera.setCameraFeed(fileURL: videoURL)

            self.isMockActive = true
            self.statusMessage = "Simulating: \(videoURL.lastPathComponent)"
            onReady()
        } catch {
            self.statusMessage = "Mock setup error: \(error.localizedDescription)"
        }
    }

    func stopSimulatedWorld(onStop: () -> Void) async {
        onStop()
        if let glasses = mockGlasses {
            glasses.doff()
            glasses.fold()
            glasses.powerOff()
            MockDeviceKit.shared.unpairDevice(glasses)
            mockGlasses = nil
        }
        MockDeviceKit.shared.disable()
        self.isMockActive = false
        self.statusMessage = "Hardware Mode"
    }
}
