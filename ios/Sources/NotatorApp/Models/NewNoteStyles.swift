import Foundation

struct NewNoteStyles {
    private static let key = "notator.newNoteStyles.v1"
    private(set) var presets = [
        NewNotePreset(),
        NewNotePreset(template: .ruledStandard),
        NewNotePreset(template: .blank)
    ]

    init(defaults: UserDefaults? = nil) {
        guard let data = defaults?.data(forKey: Self.key),
              let saved = try? PropertyListDecoder().decode([NewNotePreset].self, from: data),
              saved.count == 3, Set(saved).count == 3 else { return }
        presets = saved
    }

    mutating func record(_ preset: NewNotePreset, defaults: UserDefaults) {
        presets.removeAll { $0 == preset }
        presets.insert(preset, at: 0)
        presets = Array(presets.prefix(3))
        if let data = try? PropertyListEncoder().encode(presets) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
