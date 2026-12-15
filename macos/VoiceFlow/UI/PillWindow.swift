import AppKit
import SwiftUI
import Combine

/// Panel hostujący pill. Wymaganie techniczne bez którego cała aplikacja nie
/// działa: NIGDY nie może stać się key window, inaczej aplikacja docelowa
/// traci fokus i dyktowanie nie ma gdzie pisać.
///
/// `.nonactivatingPanel` w stylu + `canBecomeKey = false` to podwójne
/// zabezpieczenie — pierwsze mówi AppKitowi żeby nie aktywował panelu przy
/// pokazaniu, drugie odmawia fokusu nawet gdyby ktoś kliknął w pill.
final class PillPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false // cień daje SwiftUI (PillView), żeby nie dublować się z panelem
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // SwiftUI hosts controls and selectable text. Only explicit drag
        // surfaces should move this non-activating panel.
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
        animationBehavior = .none // własne animacje wjazdu robi PillView, panel się nie ma dublować
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct PillDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        private var grabOffset: NSPoint?

        override func mouseDown(with event: NSEvent) {
            grabOffset = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let grabOffset else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(NSPoint(x: pointer.x - grabOffset.x, y: pointer.y - grabOffset.y))
        }

        override func mouseUp(with event: NSEvent) {
            grabOffset = nil
        }
    }
}

/// Measures the exact SwiftUI text used in the panel. Keep its line breaks
/// fixed during a resize so every intermediate frame reveals the same layout.
final class PillWindowController: NSObject {
    let model: PillViewModel
    private let panel: PillPanel
    private let hosting: NSHostingView<PillView>
    private let measure = NSHostingView(rootView: PillTranscript(text: "", width: 420))
    private var cancellables: Set<AnyCancellable> = []
    private let bottomMargin: CGFloat = 28
    private let defaults: UserDefaults
    private var userCenter: CGPoint?
    private var motion: Timer?
    private var targetFrame: NSRect?
    private var isProgrammaticMove = false
    private static let compact = NSSize(width: 96, height: 42)
    static let confirmationDuration: TimeInterval = 0.88

    private func currentSize() -> NSSize {
        switch model.phase {
        case .transcribing, .finalizing:
            guard !model.liveText.isEmpty else { return NSSize(width: 152, height: 44) }
            let screen = targetScreen()?.visibleFrame.size ?? NSSize(width: 1024, height: 768)
            // Outer inset, side padding, meter and gap in DictationCapsule.
            let chrome: CGFloat = 2 * (4 + 16) + 30 + 12
            let limit = min(420, floor(screen.width * 0.7) - chrome)
            let sample = String(model.liveText.prefix(80)) as NSString
            let font = NSFont.systemFont(ofSize: 14, weight: .medium)
            let width = min(limit, max(80, ceil(sample.size(withAttributes: [.font: font]).width) + 4))
            if model.transcriptWidth != width { model.transcriptWidth = width }
            measure.rootView = PillTranscript(text: model.liveText, width: width)
            let height = ceil(measure.fittingSize.height) + 2 * (4 + 11)
            let maxHeight = floor(screen.height * 0.55)
            let overflows = height > maxHeight
            if model.transcriptOverflows != overflows { model.transcriptOverflows = overflows }
            return NSSize(width: width + chrome, height: min(max(52, height), maxHeight))
        case .inserted: return NSSize(width: 132, height: 44)
        case .result: return NSSize(width: 380, height: 176)
        case .error: return NSSize(width: 360, height: 92)
        case .assistant:
            if livePanel { return model.liveLayout.size }
            return NSSize(width: 460, height: assistantReplyBucket == 0 ? 118 : assistantReplyBucket < 160 ? 176 : 248)
        default: return Self.compact
        }
    }

    private var livePanel: Bool {
        MainActor.assumeIsolated { model.assistant?.isLive == true }
    }
    private var collapse: DispatchWorkItem?
    private var assistantReplyBucket = 0
    private var modeCancellable: AnyCancellable?
    private var assistantCancellable: AnyCancellable?

    init(model: PillViewModel = PillViewModel(), defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
        let initialRect = NSRect(origin: .zero, size: Self.compact)
        panel = PillPanel(contentRect: initialRect)
        hosting = NSHostingView(rootView: PillView(model: model))
        hosting.sizingOptions = []
        hosting.frame = initialRect
        panel.contentView = hosting

        if defaults.object(forKey: SettingsKeys.pillPositionX) != nil,
           defaults.object(forKey: SettingsKeys.pillPositionY) != nil {
            userCenter = CGPoint(
                x: defaults.double(forKey: SettingsKeys.pillPositionX),
                y: defaults.double(forKey: SettingsKeys.pillPositionY)
            )
        }

        super.init()

        model.$phase.combineLatest(model.$liveText)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                guard let self, panel.isVisible else { return }
                resize(to: currentSize())
            }
            .store(in: &cancellables)
        model.$assistant
            .receive(on: DispatchQueue.main)
            .sink { [weak self] assistant in MainActor.assumeIsolated { self?.observeMode(assistant) } }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidMove), name: NSWindow.didMoveNotification, object: panel
        )
    }

    deinit {
        motion?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    // A one-shot session can switch to continuous listening without replacing its model.
    @MainActor private func observeMode(_ assistant: AssistantModel?) {
        observeAssistant(assistant)
        modeCancellable = assistant?.$isLive.removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak assistant] _ in self?.observeAssistant(assistant) }
    }

    @MainActor private func observeAssistant(_ assistant: AssistantModel?) {
        collapse?.cancel()
        model.liveLayout = .compact
        if let assistant, assistant.isLive {
            // Meter samples must never restart the idle delay or resize the panel.
            assistantCancellable = assistant.$status.removeDuplicates().combineLatest(
                assistant.$isHearing.removeDuplicates(), assistant.$userText.removeDuplicates(), assistant.$replyText.map(\.isEmpty).removeDuplicates()
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak assistant] _ in
                guard let self, let assistant, model.assistant === assistant else { return }
                updateLiveLayout(assistant)
            }
            return
        }
        assistantCancellable = assistant?.$replyText
            .map { $0.isEmpty ? 0 : $0.count < 160 ? 1 : 200 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] bucket in
                guard let self else { return }
                assistantReplyBucket = bucket
                if model.phase == .assistant { resize(to: currentSize()) }
            }
    }

    @MainActor private func updateLiveLayout(_ agent: AssistantModel) {
        collapse?.cancel()
        let quiet = agent.status == .listening && !agent.isHearing && agent.userText != "…"
        if !quiet {
            model.liveLayout = .activeLayout(for: agent)
        } else if agent.userText.isEmpty && agent.replyText.isEmpty {
            model.liveLayout = .compact
        }
        if model.phase == .assistant { resize(to: currentSize()) }
        guard (quiet || agent.status == .done), model.liveLayout != .compact else { return }
        let work = DispatchWorkItem { [weak self, weak agent] in
            guard let self, let agent, model.assistant === agent else { return }
            model.liveLayout = .compact
            if model.phase == .assistant { resize(to: currentSize()) }
        }
        collapse = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    @objc private func windowDidMove() {
        guard !isProgrammaticMove, NSEvent.pressedMouseButtons & 1 == 1 else { return }
        motion?.invalidate()
        targetFrame = nil
        // Przeciągnięcie przez użytkownika — zapamiętaj ŚRODEK i zapisz trwale.
        let frame = panel.frame
        let center = CGPoint(x: frame.midX, y: frame.midY)
        userCenter = center
        defaults.set(Double(center.x), forKey: SettingsKeys.pillPositionX)
        defaults.set(Double(center.y), forKey: SettingsKeys.pillPositionY)
    }

    func show() {
        resize(to: currentSize(), animated: panel.isVisible)
        panel.orderFrontRegardless() // NIGDY makeKeyAndOrderFront — to by aktywowało panel
    }

    func hide() {
        motion?.invalidate()
        targetFrame = nil
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    /// Numer okna dla `screencapture -l` — do zrzutów pilla w trybie demo.
    var windowNumber: Int { panel.windowNumber }

    /// Zrzut treści pilla PROSTO Z WIDOKU (bez zgody na nagrywanie ekranu,
    /// której proces w terminalu zwykle nie ma). Tryb demo pisze nim klatki.
    func snapshotPNG() -> Data? {
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// Przesuwa pill nad wskazane okno (współrzędne z `CGWindowList`, czyli
    /// z zerem w LEWYM GÓRNYM rogu ekranu głównego — NSWindow liczy od dołu,
    /// stąd odbicie). Tryb nasłuchu używa tego, żeby było widać gołym okiem,
    /// do którego terminala pójdzie prompt: „terminal pierwszy" ma świecić
    /// nad terminalem pierwszym, a nie w losowym rogu ekranu.
    func moveOverWindow(x: Int, y: Int, width: Int, height: Int) {
        guard let mainScreen = NSScreen.screens.first else { return }
        let size = panel.frame.size
        let flippedY = mainScreen.frame.height - CGFloat(y + height)
        let origin = CGPoint(
            x: CGFloat(x) + (CGFloat(width) - size.width) / 2,
            y: flippedY + 24   // tuż nad dolną krawędzią okna
        )
        panel.setFrameOrigin(origin)
    }

    /// Ekran z aktywnym oknem — najlepsze przybliżenie bez czytania listy
    /// okien innych aplikacji: ekran zawierający kursor myszy, bo tam
    /// zazwyczaj jest uwaga użytkownika, z fallbackiem na ekran główny.
    private func targetScreen() -> NSScreen? {
        if panel.isVisible, let screen = panel.screen { return screen }
        if let userCenter, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(userCenter) }) { return screen }
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
    }

    private func resize(to size: NSSize, animated: Bool = true) {
        guard let screen = targetScreen() else { return }
        let visible = screen.visibleFrame
        let width = min(size.width, visible.width * 0.7)

        let x: CGFloat
        let y: CGFloat
        if let userCenter, visible.insetBy(dx: -40, dy: -40).contains(userCenter) {
            // Użytkownik gdzieś przeciągnął pilla — trzymaj TEN SAM środek przy
            // każdej zmianie rozmiaru (fazy), zamiast wracać do domyślnej pozycji.
            x = userCenter.x - width / 2
            y = userCenter.y - size.height / 2
        } else {
            // Domyślna pozycja (nigdy nie przeciągane, albo stary punkt spoza
            // aktualnych ekranów po zmianie konfiguracji monitorów).
            x = visible.midX - width / 2
            y = visible.minY + bottomMargin
        }
        let frame = NSRect(x: max(visible.minX, min(x, visible.maxX - width)),
                           y: max(visible.minY, min(y, visible.maxY - size.height)),
                           width: width, height: size.height)

        let confirming = model.phase == .inserted
        if targetFrame == frame && panel.alphaValue == 1 { return }
        motion?.invalidate()
        targetFrame = frame
        panel.alphaValue = 1
        let movingText = model.phase == .transcribing || model.phase == .finalizing
        let live = model.phase == .assistant && livePanel
        guard animated, movingText || confirming || live, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            apply(frame)
            return
        }

        // Retarget from the current frame when a partial is revised mid-flight.
        let start = panel.frame
        let started = CACurrentMediaTime()
        let duration = confirming || live ? 0.3 : 0.18
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let elapsed = CACurrentMediaTime() - started
            let t = min(1, max(0, (elapsed - (confirming ? 0.1 : 0)) / duration))
            let eased = t * t * (3 - 2 * t)
            if panel.frame != frame {
                func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (a + (b - a) * eased).rounded() }
                apply(t == 1 ? frame : NSRect(x: blend(start.minX, frame.minX), y: blend(start.minY, frame.minY),
                                              width: blend(start.width, frame.width), height: blend(start.height, frame.height)))
            }
            if confirming {
                let remaining = Self.confirmationDuration - elapsed
                panel.alphaValue = max(0, min(1, remaining / 0.18))
                if remaining <= 0 { timer.invalidate() }
            } else if t == 1 {
                timer.invalidate()
            }
        }
        motion = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func apply(_ frame: NSRect) {
        isProgrammaticMove = true
        panel.setFrame(frame, display: true)
        isProgrammaticMove = false
    }
}
