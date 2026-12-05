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

/// Właściciel cyklu życia panelu + pozycjonowania.
///
/// Redesign 2026-08-09: PillView jest teraz kartą (VStack, tekst zawijany na
/// kilka linii, `.result` ze scrollem) — jej naturalny rozmiar zależy od
/// TREŚCI (długość tekstu), nie tylko od fazy jak poprzednio. Zamiast
/// zgadywać szerokość/wysokość z wyprzedzeniem, okno MIERZY SIĘ do realnego
/// rozmiaru `NSHostingView` (`fittingSize`) po każdej zmianie fazy/tekstu —
/// to jedyny sposób, żeby karta z przyciskiem kopiowania i wieloliniowym
/// tekstem nigdy nie była ani za ciasna (obcięta treść), ani za luźna (dziura).
final class PillWindowController: NSObject {
    let model: PillViewModel
    private let panel: PillPanel
    private let hosting: NSHostingView<PillView>
    private var cancellables: Set<AnyCancellable> = []

    private let bottomMargin: CGFloat = 28
    private let defaults: UserDefaults

    /// Środek okna, do którego wraca po każdej zmianie rozmiaru (fazy). `nil`
    /// dopóki użytkownik nigdy nie przeciągnął pilla — wtedy liczymy domyślną
    /// pozycję (wyśrodkowany, przy dolnej krawędzi) jak dotychczas.
    private var userCenter: CGPoint?
    /// Odróżnia przesunięcie okna PRZEZ NAS (`resize(to:)`) od realnego
    /// przeciągnięcia myszą przez użytkownika — inaczej każda zmiana fazy
    /// zostałaby błędnie zapisana jako "nowa pozycja użytkownika".
    private var isProgrammaticMove = false

    /// Rozmiar zależy WYŁĄCZNIE od fazy, NIGDY od długości tekstu w danej
    /// chwili. Wcześniejsza wersja mierzyła się do treści przy KAŻDEJ zmianie
    /// `liveText` (czyli przy każdym słowie z ASR) — okno skakało kilka razy
    /// na sekundę. Teraz tekst rośnie i zawija się PŁYNNIE wewnątrz stałej
    /// ramki (SwiftUI samo animuje layout tekstu), a okno zmienia rozmiar
    /// tylko przy przejściu między fazami — realnie rzadko, nie co słowo.
    private static func targetSize(for phase: PillPhase, assistantReplyLength: Int = 0) -> NSSize {
        switch phase {
        case .transcribing: NSSize(width: 340, height: 60)
        case .arming, .listening: NSSize(width: 96, height: 42)
        case .result: NSSize(width: 380, height: 176)
        case .error: NSSize(width: 360, height: 92)
        case .assistant:
            // Trzy stałe wysokości zamiast mierzenia treści co token: karta
            // rośnie najwyżej dwa razy na odpowiedź i nie skacze w trakcie.
            NSSize(width: 460, height: assistantReplyLength == 0 ? 118 : assistantReplyLength < 160 ? 176 : 248)
        default: NSSize(width: 196, height: 44)
        }
    }

    private var assistantReplyBucket = 0
    private var assistantCancellable: AnyCancellable?

    private func currentSize() -> NSSize {
        Self.targetSize(for: model.phase, assistantReplyLength: assistantReplyBucket)
    }

    init(model: PillViewModel = PillViewModel(), defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
        let initialRect = NSRect(origin: .zero, size: Self.targetSize(for: model.phase))
        panel = PillPanel(contentRect: initialRect)
        hosting = NSHostingView(rootView: PillView(model: model))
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

        model.$phase
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self else { return }
                resize(to: Self.targetSize(for: phase, assistantReplyLength: assistantReplyBucket))
            }
            .store(in: &cancellables)
        model.$assistant
            .receive(on: DispatchQueue.main)
            .sink { [weak self] assistant in MainActor.assumeIsolated { self?.observeAssistant(assistant) } }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidMove), name: NSWindow.didMoveNotification, object: panel
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Długość odpowiedzi asystenta w trzech przedziałach — zmiana przedziału
    /// zmienia wysokość karty.
    @MainActor private func observeAssistant(_ assistant: AssistantModel?) {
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

    @objc private func windowDidMove() {
        guard !isProgrammaticMove else { return }
        // Przeciągnięcie przez użytkownika — zapamiętaj ŚRODEK i zapisz trwale.
        let frame = panel.frame
        let center = CGPoint(x: frame.midX, y: frame.midY)
        userCenter = center
        defaults.set(Double(center.x), forKey: SettingsKeys.pillPositionX)
        defaults.set(Double(center.y), forKey: SettingsKeys.pillPositionY)
    }

    func show() {
        resize(to: currentSize(), animated: false)
        panel.orderFrontRegardless() // NIGDY makeKeyAndOrderFront — to by aktywowało panel
    }

    func hide() {
        panel.orderOut(nil)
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

        isProgrammaticMove = true

        // No competing AppKit/SwiftUI geometry animations or delayed move callbacks.
        panel.setFrame(frame, display: true)
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        isProgrammaticMove = false
    }
}
