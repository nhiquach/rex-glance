import AppCore
import GlanceCore
import HUDUI
import RemoteTransport

enum AppWiring {
    @MainActor
    static func makeCoordinator() -> AppCoordinator {
        let forwardManager = RemoteForwardManager()
        return AppCoordinator(
            source: TransportRouter(forwardManager: forwardManager),
            hud: HUDWindowController(),
            injector: SteeringInjector(),
            journal: ReviewJournal(directory: GlanceConstants.applicationSupportDirectory),
            forwardManager: forwardManager,
            enrichNotes: { notes, document, target in
                await CropUploader.attachCrops(to: notes, imageData: document.binaryData, target: target)
            }
        )
    }
}
