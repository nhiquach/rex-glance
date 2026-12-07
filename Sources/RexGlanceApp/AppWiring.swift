import AppCore
import HUDUI
import RemoteTransport

enum AppWiring {
    @MainActor
    static func makeCoordinator() -> AppCoordinator {
        AppCoordinator(
            source: TransportRouter(),
            hud: HUDWindowController(),
            injector: SteeringInjector(),
            enrichNotes: { notes, document, target in
                await CropUploader.attachCrops(to: notes, imageData: document.binaryData, target: target)
            }
        )
    }
}
