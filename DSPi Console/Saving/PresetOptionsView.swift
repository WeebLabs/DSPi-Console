import SwiftUI

/// What the active preset brings back besides its sound.
struct PresetOptionsView: View {
    let title: String
    let recall: PresetRecall
    let hasUnsavedChanges: Bool
    var set: (PresetRecall) -> Void
    var save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Preset Options").font(.callout.weight(.medium))
                Text("What \"\(title)\" brings back besides its sound. Whatever is off stays as it is when you load it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                option("Input", .input)
                option("Listening volume", .listeningVolume)
                option("Master volume", .masterVolume)
                option("Wiring", .wiring, caption: recall.contains(.wiring)
                       ? "Changes to pins, output types and inputs belong to this preset. Turning this off goes back to the device's wiring at once."
                       : "Pins, output types and inputs. The preset starts with a copy of what is in use now.")
            }

            if hasUnsavedChanges {
                Divider()
                HStack(spacing: 8) {
                    Text("Stored when you save the preset.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Save Preset", action: save).controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
    }

    private func option(_ name: String, _ part: PresetRecall, caption: String? = nil) -> some View {
        Toggle(isOn: Binding(get: { recall.contains(part) },
                             set: { set($0 ? recall.union(part) : recall.subtracting(part)) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.callout)
                if let caption {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox)
    }
}

/// On the Settings pages whose changes go to the active preset instead of the device.
struct PresetWiringRow: View {
    let title: String
    let hasUnsavedChanges: Bool
    var save: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "cable.connector")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("\"\(title)\" uses its own wiring").font(.caption)
                Text("Pin, output and input changes are saved with the preset.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if hasUnsavedChanges { Button("Save Preset", action: save) }
        }
        .controlSize(.small)
    }
}
