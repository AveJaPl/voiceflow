import SwiftUI
import AppKit

/// Napędza wygląd pilla. Kontrakt: `phase` + `audioLevel` (RMS 0...1) +
/// `liveText` + `resultText`; asystent ma własny model (`AssistantModel`).
final class PillViewModel: ObservableObject {
    @Published var phase: PillPhase = .idle
    @Published var audioLevel: Float = 0
    /// Tekst BIEŻĄCEJ wypowiedzi (od ostatniego wciśnięcia skrótu).
    @Published var liveText: String = ""
    /// Nazwa terminala, dla którego tryb nasłuchu zbiera teraz prompt.
    @Published var ambientTarget: String?
    /// Pełny tekst po zakończeniu — karta z „Kopiuj”, gdy wklejenie się nie udało.
    @Published var resultText: String = ""
    /// Rośnie przy każdym nowym uzbrojeniu (zachowane dla zgodności).
    @Published var armTrigger: Int = 0
    /// Co teraz robi domykanie: „Przepisuję”, „Wygładzam”.
    @Published var finalizingDetail: String = ""
    /// Wbudowany mikrofon zamiast słuchawek — mała etykieta w kapsule.
    @Published var microphoneNote: String?
    /// Karta asystenta (nil = zwykłe dyktowanie).
    @Published var assistant: AssistantModel?

    init(phase: PillPhase = .idle, audioLevel: Float = 0, liveText: String = "", resultText: String = "") {
        self.phase = phase
        self.audioLevel = audioLevel
        self.liveText = liveText
        self.resultText = resultText
    }
}

/// Paleta pilla: grafit z białym, jeden akcent na nagrywanie. Bez blur i
/// gradientów — pill ma być czytelny na każdym tle i nie zwracać uwagi.
private enum PillStyle {
    static let surface = Color(red: 0.075, green: 0.075, blue: 0.085)
    static let stroke = Color.white.opacity(0.12)
    static let secondary = Color.white.opacity(0.62)
    static let tertiary = Color.white.opacity(0.4)
    static let recording = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let success = Color(red: 0.36, green: 0.84, blue: 0.53)
}

struct PillView: View {
    @ObservedObject var model: PillViewModel

    var body: some View {
        Group {
            if model.phase == .assistant, let assistant = model.assistant {
                AssistantCard(assistant: assistant, pill: model)
            } else if model.phase == .result {
                ResultCard(text: model.resultText)
            } else if case .error(let reason) = model.phase {
                ErrorCard(reason: reason)
            } else {
                DictationCapsule(model: model)
            }
        }
        .foregroundStyle(.white)
        .padding(4)
    }
}

// MARK: - Kapsuła dyktowania

private struct DictationCapsule: View {
    @ObservedObject var model: PillViewModel

    var body: some View {
        HStack(spacing: 10) {
            leading.frame(width: 16, height: 16)
            Group {
                switch model.phase {
                case .listening, .transcribing, .arming:
                    VoiceWaveform(level: model.audioLevel, barCount: 21)
                        .frame(height: 20)
                case .finalizing:
                    Text(model.finalizingDetail.isEmpty ? "Przepisuję" : model.finalizingDetail)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(PillStyle.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentTransition(.opacity)
                case .inserted:
                    Text("Wklejono")
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                default:
                    Text("VoiceFlow").font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let note = model.microphoneNote, model.phase == .listening || model.phase == .transcribing {
                Text(note).font(.system(size: 10, weight: .medium)).foregroundStyle(PillStyle.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PillStyle.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(PillStyle.stroke, lineWidth: 1))
        .overlay(PillDragArea().accessibilityHidden(true))
        .animation(.easeOut(duration: 0.15), value: model.phase)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private var leading: some View {
        switch model.phase {
        case .listening, .transcribing, .arming:
            RecordingDot()
        case .finalizing:
            ProgressView().controlSize(.mini).tint(.white)
        case .inserted:
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(PillStyle.success)
        default:
            Image(systemName: "mic.fill").font(.system(size: 11, weight: .medium))
        }
    }

    private var accessibilityText: String {
        switch model.phase {
        case .listening, .transcribing, .arming: "Nagrywanie"
        case .finalizing: model.finalizingDetail.isEmpty ? "Przepisuję" : model.finalizingDetail
        case .inserted: "Wklejono"
        default: "VoiceFlow"
        }
    }
}

private struct RecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var pulse = false

    var body: some View {
        Circle().fill(PillStyle.recording)
            .frame(width: 8, height: 8)
            .opacity(pulse ? 0.45 : 1)
            .onAppear {
                guard !reducedMotion else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            }
    }
}

// MARK: - Karty

private struct CardChrome<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(PillStyle.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PillStyle.stroke, lineWidth: 1))
    }
}

/// Tylko gdy wklejenie się nie udało: tekst jest tutaj i w historii.
private struct ResultCard: View {
    let text: String
    @State private var copied = false

    var body: some View {
        CardChrome {
            VStack(alignment: .leading, spacing: 10) {
                Label("Nie udało się wkleić. Tekst jest w schowku po kliknięciu.", systemImage: "doc.on.clipboard")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(PillStyle.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(PillDragArea().accessibilityHidden(true))
                ScrollView {
                    Text(text).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                Button(copied ? "Skopiowano" : "Kopiuj tekst") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
        }
    }
}

private struct ErrorCard: View {
    let reason: String
    var body: some View {
        CardChrome {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(reason).font(.system(size: 12)).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            }
        }
        .overlay(PillDragArea().accessibilityHidden(true))
    }
}

/// Karta rozmowy z asystentem.
private struct AssistantCard: View {
    @ObservedObject var assistant: AssistantModel
    @ObservedObject var pill: PillViewModel

    var body: some View {
        CardChrome {
            VStack(alignment: .leading, spacing: 10) {
                header
                if !assistant.userText.isEmpty {
                    Text(assistant.userText)
                        .font(.system(size: 12))
                        .foregroundStyle(PillStyle.secondary)
                        .lineLimit(2)
                }
                if !assistant.replyText.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(assistant.replyText)
                                .font(.system(size: 13.5))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .id("reply")
                        }
                        .onChange(of: assistant.replyText) { _, _ in proxy.scrollTo("reply", anchor: .bottom) }
                    }
                } else if assistant.status == .listening {
                    Text(placeholder).font(.system(size: 12)).foregroundStyle(PillStyle.tertiary)
                }
                Spacer(minLength: 0)
                footer
            }
        }
    }

    private var placeholder: String {
        assistant.status == .listening ? "Mów. Puść skrót, gdy skończysz." : "…"
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                statusIcon.frame(width: 14, height: 14)
                Text(assistant.status.label)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let executor = assistant.executor {
                    Text(executor).font(.system(size: 10, weight: .medium)).foregroundStyle(PillStyle.tertiary).lineLimit(1)
                }
            }
            .frame(minHeight: 18)
            .overlay(PillDragArea().accessibilityHidden(true))
            Button {
                NotificationCenter.default.post(name: .assistantCloseRequested, object: nil)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .foregroundStyle(PillStyle.secondary)
            .help("Zakończ rozmowę (Esc)")
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch assistant.status {
        case .listening:
            RecordingDot()
        case .thinking, .searching, .working:
            ProgressView().controlSize(.mini).tint(.white)
        case .speaking:
            Image(systemName: "speaker.wave.2.fill").font(.system(size: 11))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.yellow)
        default:
            Image(systemName: "sparkles").font(.system(size: 11))
        }
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 10) {
            if assistant.status == .listening {
                VoiceWaveform(level: pill.audioLevel, barCount: 21).frame(width: 140, height: 18)
            } else {
                Text("Przytrzymaj skrót, żeby odpowiedzieć")
                    .font(.system(size: 10.5)).foregroundStyle(PillStyle.tertiary)
            }
            Spacer()
            if assistant.status.isBusy || assistant.status == .speaking {
                Button("Stop") { NotificationCenter.default.post(name: .assistantStopRequested, object: nil) }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
    }
}

extension Notification.Name {
    static let assistantCloseRequested = Notification.Name("voiceflow.assistantCloseRequested")
    static let assistantStopRequested = Notification.Name("voiceflow.assistantStopRequested")
}
