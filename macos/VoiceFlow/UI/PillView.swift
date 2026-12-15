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
    /// Lay out text at its final width even while the panel is expanding.
    @Published var transcriptWidth: CGFloat = 420
    @Published var transcriptOverflows = false
    /// Wbudowany mikrofon zamiast słuchawek — mała etykieta w kapsule.
    @Published var microphoneNote: String?
    /// Karta asystenta (nil = zwykłe dyktowanie).
    @Published var assistant: AssistantModel?
    @Published var liveLayout: LiveCardLayout = .compact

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
    static let surface = Color(red: 0.11, green: 0.13, blue: 0.14)
    static let stroke = Color.white.opacity(0.12)
    static let secondary = Color.white.opacity(0.62)
    static let tertiary = Color.white.opacity(0.4)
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

/// Reveal only the new tail of a hypothesis. A correction updates the
/// existing line in place, even when it changes the length of a word.
struct PillTyping {
    private let start: Int
    let end: Int

    init(displayed: String, target: String) {
        end = target.count
        let previous = displayed.count
        let corrected = !target.hasPrefix(displayed)
        let sameEnding = corrected && target.hasSuffix(displayed.suffix(8))
        // Jump ahead on a large update instead of building a playback queue.
        start = sameEnding ? end : min(end, max(previous + 1, end - 18))
    }

    func visibleCount(after elapsed: TimeInterval) -> Int {
        let duration = min(0.18, Double(end - start) * 0.018)
        guard elapsed < duration else { return end }
        return start + Int(Double(end - start) * max(0, elapsed) / duration)
    }
}

struct PillTranscript: View {
    let text: String
    let width: CGFloat
    var typing = false
    @State private var displayed = ""

    // Reserve room for the entire word from the first frame. Its letters
    // then appear on the right line without jumping as the word grows.
    private var line: Text {
        guard typing, displayed != text else { return Text(verbatim: text) }
        let split = text.index(text.startIndex, offsetBy: displayed.count, limitedBy: text.endIndex) ?? text.endIndex
        let visible = Text(verbatim: String(text[..<split]))
        let pending = Text(verbatim: String(text[split...])).foregroundColor(.clear)
        return Text("\(visible)\(pending)")
    }

    var body: some View {
        line
            .font(.system(size: 14, weight: .medium))
            .lineSpacing(3)
            .multilineTextAlignment(.leading)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: text))
            .task(id: typing ? text : nil) {
                guard typing else { return }
                let plan = PillTyping(displayed: displayed, target: text)
                let start = CACurrentMediaTime()
                while !Task.isCancelled {
                    let count = plan.visibleCount(after: CACurrentMediaTime() - start)
                    if count == plan.end {
                        displayed = text
                        return
                    }
                    displayed = String(text.prefix(count))
                    do { try await Task.sleep(for: .milliseconds(16)) }
                    catch { return }
                }
            }
    }
}

private struct DictationCapsule: View {
    @ObservedObject var model: PillViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasEarlierLines = false

    private var hasTranscript: Bool {
        !model.liveText.isEmpty && (model.phase == .transcribing || model.phase == .finalizing)
    }

    @ViewBuilder private var transcriptArea: some View {
        let transcript = PillTranscript(text: model.liveText, width: model.transcriptWidth,
                                        typing: model.phase == .transcribing && !reduceMotion)
            .contentTransition(.identity)
            .overlay(PillDragArea().accessibilityHidden(true))

        if model.transcriptOverflows {
            ScrollView(.vertical) { transcript }
                .scrollIndicators(.never)
                .defaultScrollAnchor(.bottomLeading)
                .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 1 } action: { _, scrolled in
                    hasEarlierLines = scrolled
                }
                .mask {
                    VStack(spacing: 0) {
                        if hasEarlierLines {
                            LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                        }
                        Rectangle()
                    }
                }
                .padding(.vertical, 11)
        } else {
            // Keep the first line still while the panel opens below it.
            GeometryReader { _ in
                transcript
                    .frame(minHeight: 22)
                    .padding(.top, 11)
            }
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
        ZStack {
            if model.phase == .inserted {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark").foregroundStyle(PillStyle.success)
                    Text("Wklejono")
                }
                .font(.system(size: 13, weight: .medium))
                .fixedSize()
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else {
                HStack(spacing: 12) {
                    if model.phase == .finalizing {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 16, weight: .semibold))
                            .symbolEffect(.bounce.down, options: .repeating, isActive: !reduceMotion)
                            .frame(width: 30, height: 22)
                            .accessibilityLabel("Wklejam")
                    } else {
                        VoiceWaveform(level: min(1, model.audioLevel * 1.16), barCount: 9)
                            .frame(width: 30, height: 22)
                            .accessibilityLabel("Nagrywanie")
                    }
                    if hasTranscript {
                        transcriptArea
                            // Reveal new words without shifting the meter.
                            .frame(width: model.transcriptWidth)
                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .leading)
                            .clipped()
                            .transition(.opacity)
                    } else if model.phase == .finalizing {
                        Text("Wklejam…").font(.system(size: 13, weight: .medium)).fixedSize()
                    }
                }
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background(PillStyle.surface, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(PillStyle.stroke, lineWidth: 1))
        .overlay(alignment: .leading) {
            // Keep the entire compact pill draggable. In the expanded state the
            // text has its own drag surface so wheel input can still scroll it.
            PillDragArea().frame(width: hasTranscript ? 58 : nil).accessibilityHidden(true)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: model.phase)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Karty

private struct CardChrome<Content: View>: View {
    var light = false
    var inset: CGFloat = 14
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(light ? Color(nsColor: .white) : PillStyle.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(light ? Color.black.opacity(0.16) : PillStyle.stroke, lineWidth: 1))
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
        if assistant.isLive {
            LiveAgentCard(agent: assistant, layout: pill.liveLayout)
        } else {
            conversation
        }
    }

    private var conversation: some View {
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
                    Text("Mów. Puść skrót, gdy skończysz.").font(.system(size: 12)).foregroundStyle(PillStyle.tertiary)
                }
                Spacer(minLength: 0)
                footer
            }
        }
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
            Image(systemName: "waveform")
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

enum LiveCardLayout {
    case compact, hearing, action, reply, failure

    var size: CGSize {
        switch self {
        case .compact: CGSize(width: 174, height: 44)
        case .hearing: CGSize(width: 320, height: 58)
        case .action: CGSize(width: 430, height: 98)
        case .failure: CGSize(width: 430, height: 150)
        case .reply: CGSize(width: 430, height: 192)
        }
    }

    @MainActor static func activeLayout(for agent: AssistantModel) -> Self {
        if case .failed = agent.status { return .failure }
        if agent.status == .listening && (agent.isHearing || agent.userText == "…") { return .hearing }
        if !agent.replyText.isEmpty || agent.status == .speaking { return .reply }
        return agent.userText.isEmpty && agent.status == .listening ? .hearing : .action
    }
}

private struct LiveAgentCard: View {
    @ObservedObject var agent: AssistantModel
    let layout: LiveCardLayout
    @Environment(\.colorScheme) private var scheme
    private var light: Bool { scheme == .light }
    private var ink: Color { light ? PillStyle.surface : .white }
    private var accent: Color { light ? Color(red: 0.02, green: 0.48, blue: 0.29) : PillStyle.success }
    private var compact: Bool { layout == .compact }
    private var failure: String? {
        if case .failed(let reason) = agent.status { return reason }
        return nil
    }

    private var message: String {
        guard let failure else { return agent.replyText }
        if agent.replyText.isEmpty || agent.replyText == failure || failure.hasPrefix("Codex:") { return failure }
        return failure + "\n" + agent.replyText
    }

    var body: some View {
        CardChrome(light: light, inset: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    HStack(spacing: 9) {
                        if failure != nil {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(ink.opacity(0.75))
                        } else {
                            Circle().fill(accent).frame(width: 7, height: 7)
                        }
                        Text(compact ? "Na żywo" : failure == nil ? agent.status.label : "Nie udało się")
                            .font(.system(size: 12.5, weight: .semibold)).lineLimit(1).layoutPriority(1)
                        if compact || layout == .hearing {
                            VoiceWaveform(level: agent.audioLevel, tint: agent.isHearing ? accent : ink.opacity(0.66),
                                          barCount: compact ? 9 : 23)
                                .frame(height: 20)
                        }
                        if !compact {
                            Spacer(minLength: 0)
                            if let executor = agent.executor {
                                Text(executor).font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(ink.opacity(0.74)).lineLimit(1)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(ink.opacity(0.075), in: Capsule())
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .overlay(PillDragArea().accessibilityHidden(true))
                    if !compact && (agent.status.isBusy || agent.status == .speaking) {
                        LiveControl(stop: true, ink: ink)
                    }
                    LiveControl(stop: false, ink: ink)
                }
                .padding(.trailing, compact ? 6 : 9)
                if layout != .compact && layout != .hearing {
                    if !agent.userText.isEmpty && agent.userText != "…" {
                        Text(agent.userText).font(.system(size: 12.5)).foregroundStyle(ink.opacity(0.69))
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true).padding(.trailing, 16)
                    }
                    if layout == .reply || layout == .failure {
                        ScrollViewReader { proxy in
                            ScrollView {
                                Text(message).font(.system(size: 14)).lineSpacing(2)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 16).id("answer")
                            }
                            .onChange(of: agent.replyText) { _, _ in proxy.scrollTo("answer", anchor: .bottom) }
                        }
                    }
                }
            }
            .padding(.leading, compact ? 13 : 16)
            .padding(.vertical, compact ? 4 : layout == .hearing ? 11 : 10)
            .foregroundStyle(ink)
            .frame(maxHeight: .infinity, alignment: compact || layout == .hearing ? .center : .top)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct LiveControl: View {
    let stop: Bool
    let ink: Color
    @State private var hovered = false

    var body: some View {
        Button {
            NotificationCenter.default.post(name: stop ? .assistantStopRequested : .assistantCloseRequested, object: nil)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: stop ? "stop.fill" : "xmark").font(.system(size: stop ? 9 : 11, weight: .semibold))
                if stop { Text("Stop").font(.system(size: 12, weight: .medium)) }
            }
            .foregroundStyle(ink.opacity(hovered ? 1 : 0.8))
            .frame(width: stop ? 62 : 28, height: 28)
            .background(ink.opacity(hovered ? 0.16 : stop ? 0.08 : 0), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .onHover { hovered = $0 }
        .accessibilityLabel(stop ? "Przerwij bieżącą akcję lub wypowiedź" : "Wyłącz nasłuch")
        .help(stop ? "Przerwij (Esc)" : "Wyłącz nasłuch")
    }
}

extension Notification.Name {
    static let assistantCloseRequested = Notification.Name("voiceflow.assistantCloseRequested")
    static let assistantStopRequested = Notification.Name("voiceflow.assistantStopRequested")
}
