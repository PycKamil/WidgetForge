import Foundation
import WidgetForgeKit

/// Ready-made widgets bundled with the app, so there is something to try before an AI client is connected.
///
/// They are files from the repo's `Examples/` folder, which the app bundles as-is (see `project.yml`),
/// so each sample has a single copy. Not every example makes a good first sample: ones that need
/// command approval, are developer tests, or hit rate-limited APIs are left out.
struct SampleWidget: Identifiable, Hashable {
    let id: String
    let blurb: String
    let spec: WidgetSpec

    /// `Examples/<id>.json` files offered as samples, in display order, with their one-line descriptions.
    private static let catalog: [(id: String, blurb: String)] = [
        ("iss-tracker", "The space station live on a world map, with its orbit."),
        ("pomodoro", "Focus timer you play and pause on the desktop. Interactive."),
        ("hacker-news", "Top stories with points and comments. Click one to open it."),
        ("golden-hour", "When golden hour starts tonight, over an illustrated sunset."),
        ("air-quality", "Live air quality and temperature from Open-Meteo."),
    ]

    static let all: [SampleWidget] = catalog.compactMap { entry in
        guard let url = Bundle.main.url(forResource: entry.id, withExtension: "json", subdirectory: "Examples"),
              let data = try? Data(contentsOf: url),
              let spec = try? JSONDecoder().decode(WidgetSpec.self, from: data)
        else {
            assertionFailure("Missing or invalid bundled sample: Examples/\(entry.id).json")
            return nil
        }
        return SampleWidget(id: entry.id, blurb: entry.blurb, spec: spec)
    }
}
