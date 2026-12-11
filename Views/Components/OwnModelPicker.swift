import SwiftUI

/// TASK-30 — the model the user's own provider answers with: picked from the provider's list once the key is
/// checked, or typed in. Saved on Return or Save; a blank one is the provider's default.
struct OwnModelPicker: View {
    let provider: LLMProvider
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var health = OwnKeyHealth.shared
    @State private var draft = ""

    var body: some View {
        let current = settings.model(for: provider)
        let models = health.models(for: provider, key: settings.apiKey(for: provider))
        HStack(spacing: MW.sp8) {
            Text("MODEL").font(MW.label).tracking(0.6).foregroundStyle(MW.textMuted)
            TextField("", text: $draft, prompt: Text(current).foregroundStyle(MW.textMuted))
                .font(MW.mono)
                .textFieldStyle(.plain)
                .foregroundStyle(MW.textPrimary)
                .padding(.horizontal, MW.sp8)
                .padding(.vertical, MW.sp4)
                .overlay(RoundedRectangle(cornerRadius: MW.rSmall, style: .continuous).stroke(MW.border, lineWidth: 0.5))
                .onSubmit { save() }
            if Self.changed(draft, from: current) {
                Button("Save") { save() }
                    .buttonStyle(.plain)
                    .font(MW.label).tracking(0.6)
                    .foregroundStyle(MW.ok)
            }
            if !models.isEmpty {
                Menu {
                    ForEach(models, id: \.self) { id in
                        Button(id) { pick(id) }
                    }
                } label: {
                    Text("LIST").font(MW.label).tracking(0.6)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .onAppear { draft = current }
    }

    /// A draft worth saving: not blank, and not the model already set.
    nonisolated static func changed(_ draft: String, from current: String) -> Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != current
    }

    private func save() {
        settings.setModel(draft, for: provider)
        draft = settings.model(for: provider)
    }

    private func pick(_ id: String) {
        settings.setModel(id, for: provider)
        draft = id
    }
}
