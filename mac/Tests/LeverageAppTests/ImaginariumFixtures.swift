import Foundation
import LeverageKit

enum ImaginariumFixtures {
    static let app = ImaginariumCatalog.Entry(
        id: "pocket-to-do", category: "apps", title: "Pocket to-do", description: "A calm to-do app.",
        minutes: 40, fills: [.init(key: "look", label: "Look", defaultValue: "paper")],
        prompt: "Build a to-do app styled like {look}.", doneWhen: ["It opens", "Tasks are kept"], needs: [],
        image: Data())

    static let picture = ImaginariumCatalog.Entry(
        id: "paper-collage", category: "pictures", title: "Paper collage", description: "A picture made from paper.",
        minutes: 10, fills: [.init(key: "subject", label: "Subject", defaultValue: "a tree")],
        prompt: "Make a paper collage of {subject}.", doneWhen: ["A picture opens", "The subject is visible"],
        needs: [.imageTool], image: Data())

    static let catalog = ImaginariumCatalog(
        version: 7, categories: [.init(id: "pictures", name: "Pictures"), .init(id: "apps", name: "Apps")],
        entries: [picture, app])
}
