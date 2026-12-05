import AVFoundation
import CoreAudio
import QuartzCore
import os.log

/// Przechwytywanie audio z mikrofonu, `.userInteractive` QoS na wątku dostawy
/// bufora — bez pośrednich kolejek między tapem a konsumentem (§5d, dźwignia 5).
final class AudioCapture {
    private let log = Logger(subsystem: "io.github.avejapl.voiceflow", category: "AudioCapture")
    private var engine = AVAudioEngine()
    /// Urządzenie, na którym faktycznie nagrywamy (nazwa do logu i pilla).
    private(set) var activeDeviceName: String?
    private let deliveryQueue = DispatchQueue(label: "io.github.avejapl.voiceflow.audio", qos: .userInteractive)
    /// Prawdziwy mikrofon, przypięty NA SZTYWNO — patrz `pinToCurrentDefaultInput()`.
    private var pinnedDeviceID: AudioDeviceID?

    /// Bufor w formacie natywnym wejścia (bez `AVAudioConverter` w gorącej ścieżce
    /// — konwersję do formatu silnika robi konsument, jeśli musi).
    var onBuffer: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
    /// RMS 0...1 tej samej ramki — do waveformu w pillu i do `Segmenter`.
    var onLevel: ((Float, TimeInterval) -> Void)?

    private(set) var isRunning = false

    /// Format wejścia sprzętowego — publiczne, żeby `SpeechEngine` mógł zbudować
    /// żądanie rozpoznawania z dokładnie tym samym formatem.
    var inputFormat: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }

    /// SOLO DO TESTÓW (`WhisperSpeechEngineTests`): jeśli ustawione, `start()`/
    /// `stop()` wołają to zamiast dotykać `AVAudioEngine`/mikrofonu — pozwala
    /// przepuścić `SessionController.beginUtterance()`/`endUtterance()` przez
    /// realny cykl bez mikrofonu, karmiąc `onBuffer`/`onLevel` ręcznie z pliku
    /// WAV, DOKŁADNIE tym samym kanałem co prawdziwe nagrywanie —
    /// `SessionController` nie wie, że nie ma mikrofonu, więc nie wymaga
    /// żadnej zmiany (docs/plans/whisper-local-engine-pl.md, kryterium #4).
    /// `nil` (domyślnie) = identyczne zachowanie jak dziś.
    var startOverride: (() throws -> Void)?
    var stopOverride: (() -> Void)?

    /// Zapamiętuje BIEŻĄCE domyślne wejście jako "prawdziwy mikrofon" i
    /// przypina do niego silnik na sztywno (`kAudioOutputUnitProperty_
    /// CurrentDevice`), niezależnie od tego, co później stanie się domyślnym
    /// wejściem systemowym. WOŁAĆ WCZEŚNIE (przy starcie aplikacji, w
    /// `prewarm()`) — zanim `InputDeviceSwitcher` kiedykolwiek podmieni
    /// systemowy domyślny wskaźnik na BlackHole. Bez tego zamiana domyślnego
    /// wejścia na czas dyktowania ogłuszyłaby TAKŻE nasze własne nagrywanie.
    func pinToCurrentDefaultInput() {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr else {
            log.error("Nie udało się odczytać domyślnego wejścia do przypięcia")
            return
        }
        pinnedDeviceID = deviceID

        guard let audioUnit = engine.inputNode.audioUnit else {
            log.error("Brak audioUnit na inputNode — nie mogę przypiąć urządzenia")
            return
        }
        var pinned = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &pinned,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status == noErr {
            log.info("Przypięto nagrywanie do urządzenia \(deviceID, privacy: .public)")
        } else {
            log.error("AudioUnitSetProperty (CurrentDevice) nie powiódł się: \(status, privacy: .public)")
        }
    }

    enum CaptureError: LocalizedError {
        case invalidInputFormat(sampleRate: Double, channels: UInt32)

        var errorDescription: String? {
            switch self {
            case let .invalidInputFormat(sampleRate, channels):
                "Urządzenie wejściowe zwróciło nieprawidłowy format (\(sampleRate) Hz, \(channels) kan.) — mikrofon mógł zostać zmieniony w trakcie."
            }
        }
    }

    func start() throws {
        guard !isRunning else { return }
        if let startOverride {
            try startOverride()
            isRunning = true
            return
        }
        selectInputDeviceForThisRecording()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)

        // `installTap` z nieprawidłowym formatem rzuca NSException, która NIE
        // JEST łapalna przez `catch` w Swifcie — wywala CAŁĄ aplikację
        // (SIGABRT, realny crash 2026-08-09 przy podmianie urządzenia
        // wejściowego w trakcie startu). Sprawdzamy format sami i zwracamy
        // normalny, obsługiwalny błąd Swift.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            log.error("Nieprawidłowy format wejścia: \(format.sampleRate, privacy: .public) Hz, \(format.channelCount, privacy: .public) kan.")
            throw CaptureError.invalidInputFormat(sampleRate: format.sampleRate, channels: format.channelCount)
        }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, time in
            guard let self else { return }
            // Metering must not wait behind recognition work on deliveryQueue.
            let level = Self.rms(of: buffer)
            let timestamp = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.onLevel?(level, timestamp)
            }
            self.deliveryQueue.async { self.onBuffer?(buffer, time) }
        }

        engine.prepare()
        try engine.start()
        isRunning = true
        log.info("AudioCapture started, format: \(format.sampleRate, privacy: .public) Hz")
    }

    func stop() {
        guard isRunning else { return }
        if let stopOverride {
            stopOverride()
            isRunning = false
            return
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        deliveryQueue.sync {} // Deliver the last captured buffer before final ASR.
        isRunning = false
        log.info("AudioCapture stopped")
    }

    // MARK: - Wybór mikrofonu

    /// Słuchawki Bluetooth nagrywają w trybie rozmów (zmierzone 1.12.2026:
    /// AirPods Pro jako wejście domyślne = 24 kHz), a otwarcie ich mikrofonu
    /// przełącza w ten tryb też odsłuch. Gdy ustawienie każe, nagrywamy wtedy
    /// wbudowanym mikrofonem.
    ///
    /// Bezpieczeństwo: urządzenie ustawiamy na ŚWIEŻYM `AVAudioEngine`, zanim
    /// ktokolwiek odczyta format wejścia. Crash z 2026-08-09 brał się z
    /// przepinania urządzenia w silniku, który już miał zainstalowany tap.
    private func selectInputDeviceForThisRecording() {
        let mode = FlowSettings.microphoneMode
        let defaultInput = AudioDevices.defaultInputDevice()
        var wanted: AudioDeviceID?
        switch mode {
        case .system:
            wanted = nil
        case .builtIn:
            wanted = AudioDevices.builtInMicrophone()
        case .builtInWhenBluetooth:
            if let defaultInput, AudioDevices.isBluetooth(defaultInput) {
                wanted = AudioDevices.builtInMicrophone()
            }
        }
        if let wanted, wanted != defaultInput {
            let fresh = AVAudioEngine()
            guard let unit = fresh.inputNode.audioUnit else { return }
            var device = wanted
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &device, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status == noErr {
                engine = fresh
                activeDeviceName = AudioDevices.name(of: wanted)
                DebugLog.write("Audio", "nagrywam z: \(activeDeviceName ?? "?") (wejście systemowe: \(defaultInput.flatMap(AudioDevices.name(of:)) ?? "?"))")
                return
            }
            DebugLog.write("Audio", "nie udało się przepiąć na wbudowany mikrofon (\(status)) — zostaje wejście systemowe")
        }
        // Wejście systemowe. Jeśli poprzednie nagranie szło z innego urządzenia,
        // wracamy do świeżego silnika, który idzie za systemem.
        if activeDeviceName != nil, engine.inputNode.audioUnit != nil {
            engine = AVAudioEngine()
        }
        activeDeviceName = nil
    }

    private static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        let samples = channelData[0]
        var sum: Float = 0
        for i in 0..<frameCount {
            let s = samples[i]
            sum += s * s
        }
        return sqrt(sum / Float(frameCount))
    }
}

/// Odczyty CoreAudio potrzebne do wyboru mikrofonu.
enum AudioDevices {
    private static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) -> T? {
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func defaultInputDevice() -> AudioDeviceID? {
        property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0))
    }

    static func transportType(_ device: AudioDeviceID) -> UInt32? {
        property(device, kAudioDevicePropertyTransportType, initial: UInt32(0))
    }

    static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        let transport = transportType(device)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func name(of device: AudioDeviceID) -> String? {
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices
    }

    static func hasInputChannels(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    /// Wbudowany mikrofon Maca (transport BuiltIn z kanałami wejścia).
    static func builtInMicrophone() -> AudioDeviceID? {
        allDevices().first { transportType($0) == kAudioDeviceTransportTypeBuiltIn && hasInputChannels($0) }
    }
}
