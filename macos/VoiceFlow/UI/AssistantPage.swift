import SwiftUI

/// Strona „Asystent”: co działa (klucze, Codex), jak go wywołać i historia rozmów.
struct AssistantPage: View {
    @ObservedObject var model: AssistantModel
    let open: () -> Void
    @State private var keysVersion = 0

    var body: some View {
        VFPageHeader(
            title: "Asystent",
            subtitle: "Rozmowa głosem: odpowiedzi, wyszukiwanie w sieci i zadania na komputerze przez Codexa."
        )

        VFSection(title: "Jak zacząć") {
            VStack(alignment: .leading, spacing: VF.Space.x8) {
                usage("Powiedz „voice command” na początku dyktowania, np. „voice command, jaka jutro pogoda w Poznaniu”.")
                usage("Karta zostaje na ekranie: kolejne przytrzymanie skrótu to odpowiedź w tej samej rozmowie.")
                usage("Zaznacz tekst i powiedz „voice command, przetłumacz to na angielski” — zaznaczenie zostanie podmienione.")
                usage("„Dzięki” albo Esc kończy rozmowę. Esc w trakcie pracy przerywa zadanie.")
            }
            HStack {
                Button("Otwórz rozmowę") { open() }
                    .buttonStyle(.borderedProminent)
                    .tint(VF.Color.text)
                    .foregroundStyle(VF.Color.background)
                Spacer()
            }
        }

        VFSection(title: "Gotowość", subtitle: "Brakujące elementy wpiszesz w Ustawienia → Flow i asystent.") {
            VStack(spacing: VF.Space.x4) {
                readiness("Transkrypcja (OpenAI)", ok: APIKeys.shared.hasKey(.openAI))
                readiness("Mózg i wygładzanie (Claude)", ok: APIKeys.shared.hasKey(.anthropic))
                readiness("Router Jev (TypeSafe)", ok: APIKeys.shared.hasKey(.typeSafe), optional: true)
                readiness("Głos ElevenLabs", ok: APIKeys.shared.hasKey(.elevenLabs), optional: true)
                readiness("Codex (wykonawca)", ok: CodexTaskRunner.resolveBinary(explicitPath: nil) != nil)
            }
            .id(keysVersion)
        }
        .onReceive(NotificationCenter.default.publisher(for: APIKeys.didChange)) { _ in keysVersion += 1 }

        VFSection(title: "Ostatnie rozmowy") {
            if model.history.isEmpty {
                Text("Jeszcze nic. Pierwsza rozmowa pojawi się tutaj.")
                    .font(VF.Font.body(12)).foregroundStyle(VF.Color.faint)
            } else {
                VStack(alignment: .leading, spacing: VF.Space.x12) {
                    ForEach(Array(model.history.prefix(50).enumerated()), id: \.element.id) { index, turn in
                        VStack(alignment: .leading, spacing: VF.Space.x4) {
                            HStack {
                                Text(turn.request).font(VF.Font.body(13)).foregroundStyle(VF.Color.text).lineLimit(2)
                                Spacer()
                                Text(Self.routeLabel(turn.route) + " · " + String(format: "%.1f s", turn.seconds))
                                    .font(VF.Font.mono(10)).foregroundStyle(VF.Color.faint)
                            }
                            if !turn.reply.isEmpty {
                                Text(turn.reply).font(VF.Font.body(12)).foregroundStyle(VF.Color.muted)
                                    .lineLimit(4).textSelection(.enabled)
                            }
                        }
                        if index < min(model.history.count, 50) - 1 { Divider().overlay(VF.Color.border) }
                    }
                }
            }
        }
    }

    private func usage(_ text: String) -> some View {
        HStack(alignment: .top, spacing: VF.Space.x8) {
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(VF.Color.faint).padding(.top, 4)
            Text(text).font(VF.Font.body(13)).foregroundStyle(VF.Color.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func readiness(_ title: String, ok: Bool, optional: Bool = false) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : optional ? "minus.circle" : "xmark.circle")
                .foregroundStyle(ok ? VF.Color.text : VF.Color.faint)
            Text(title).font(VF.Font.body(13)).foregroundStyle(ok ? VF.Color.text : VF.Color.muted)
            Spacer()
            Text(ok ? "gotowe" : optional ? "opcjonalne" : "brak").font(VF.Font.body(11)).foregroundStyle(VF.Color.faint)
        }
        .padding(.vertical, 2)
    }

    static func routeLabel(_ route: String) -> String {
        switch route {
        case AssistantIntent.computerTask.rawValue: "Codex"
        case AssistantIntent.webQuestion.rawValue: "web"
        case AssistantIntent.knowledgeQuestion.rawValue: "wiedza"
        case AssistantIntent.quickAction.rawValue: "akcja"
        case AssistantIntent.editSelection.rawValue: "edycja"
        default: "Claude"
        }
    }
}
