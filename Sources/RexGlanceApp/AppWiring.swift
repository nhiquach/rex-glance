import AppCore
import GlanceCore
import HUDUI
import RemoteTransport

enum AppWiring {
    @MainActor
    static func makeCoordinator() -> AppCoordinator {
        AppCoordinator(
            source: TransportRouter(),
            hud: HUDWindowController(),
            injector: SteeringInjector(),
            journal: ReviewJournal(directory: GlanceConstants.applicationSupportDirectory),
            enrichNotes: { notes, document, target in
                await CropUploader.attachCrops(to: notes, imageData: document.binaryData, target: target)
            }
        )
    }
}
