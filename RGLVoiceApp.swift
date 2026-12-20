import SwiftUI
import Speech
import AVFoundation

@main
struct RGLVoiceApp: App {
    var body: some Scene {
        WindowGroup { VoiceView().preferredColorScheme(.dark) }
    }
}

private struct CommandResponse: Decodable {
    let ok: Bool
    let message: String?
    let error: String?
}

@MainActor
final class VoiceController: ObservableObject {
    enum Phase { case idle, preparing, listening, processing }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status = "Powiedz polecenie"
    @Published private(set) var transcript = ""
    @Published private(set) var result = ""
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "pl-PL"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var silence: Task<Void, Never>?
    private var finalTimeout: Task<Void, Never>?
    private var tapInstalled = false
    private var finishing = false
    private var generation = UUID()

    func toggle() {
        switch phase {
        case .idle: Task { await start() }
        case .listening: finishAudio()
        case .preparing, .processing: break
        }
    }

    private func start() async {
        guard phase == .idle else { return }
        phase = .preparing
        transcript = ""; result = ""; status = "Uruchamianie mikrofonu…"
        let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else { fail("Włącz rozpoznawanie mowy w ustawieniach RGL Voice."); return }
        let mic = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            AVAudioApplication.requestRecordPermission { c.resume(returning: $0) }
        }
        guard mic else { fail("Włącz mikrofon w ustawieniach RGL Voice."); return }
        guard let recognizer, recognizer.isAvailable else { fail("Polskie rozpoznawanie mowy jest niedostępne."); return }

        let id = UUID(); generation = id; finishing = false
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            req.addsPunctuation = false
            request = req
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { fail("Mikrofon niedostępny."); return }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in req.append(buffer) }
            tapInstalled = true
            recognition = recognizer.recognitionTask(with: req) { [weak self] value, error in
                let text = value?.bestTranscription.formattedString
                let final = value?.isFinal ?? false
                let failure = error?.localizedDescription
                Task { @MainActor [weak self] in
                    self?.receive(text: text, final: final, failure: failure, id: id)
                }
            }
            engine.prepare(); try engine.start()
            phase = .listening; status = "Słucham…"
            timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finishAudio()
            }
        } catch { fail("Nie udało się uruchomić mikrofonu: " + error.localizedDescription) }
    }

    private func receive(text: String?, final: Bool, failure: String?, id: UUID) {
        guard generation == id, phase == .listening || (phase == .processing && finishing) else { return }
        if let text, !text.isEmpty {
            transcript = text
            if final {
                finishing = false
                stopRecording()
                recognition = nil
                phase = .processing; status = "Wysyłanie polecenia…"
                Task { await send(text, id: id) }
                return
            }
            if phase == .listening {
                silence?.cancel()
                silence = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled else { return }
                    self?.finishAudio()
                }
            }
        }
        if let failure { fail("Nie udało się rozpoznać polecenia: " + failure) }
    }

    private func finishAudio() {
        guard phase == .listening else { return }
        finishing = true; phase = .processing; status = "Rozpoznawanie…"
        stopRecording()
        finalTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, self?.finishing == true else { return }
            self?.fail("Nie uzyskano końcowej transkrypcji. Spróbuj ponownie.")
        }
    }

    private func stopRecording() {
        timeout?.cancel(); silence?.cancel(); finalTimeout?.cancel()
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        request?.endAudio(); request = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    func cancel() {
        generation = UUID(); finishing = false
        stopRecording(); recognition?.cancel(); recognition = nil
        phase = .idle; status = "Powiedz polecenie"
    }

    private func fail(_ message: String) {
        cancel(); result = message
    }

    private func send(_ text: String, id: UUID) async {
        guard generation == id else { return }
        do {
            guard let raw = UserDefaults.standard.string(forKey: "endpoint"), let url = URL(string: raw), url.scheme == "https", url.host != nil else { fail("Configure an HTTPS endpoint first."); return }
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // Existing native-route client identifier; not a password or credential.
            // Configure authentication on your own backend.
            req.httpBody = try JSONEncoder().encode(["text": text])
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: req)
            guard generation == id else { return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let reply = try JSONDecoder().decode(CommandResponse.self, from: data)
            result = reply.ok && code == 200 ? (reply.message ?? "Polecenie przyjęte.") : (reply.error ?? "Błąd serwera: " + String(code))
            phase = .idle; status = "Powiedz polecenie"
        } catch {
            guard generation == id else { return }
            fail("Brak potwierdzenia z RGL. Sprawdź Tailscale i stan urządzeń przed ponowieniem.")
        }
    }
}

struct VoiceView: View {
    @AppStorage("endpoint") private var endpoint = ""
    @StateObject private var voice = VoiceController()
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        VStack(spacing: 24) {
            HStack {
                Image(systemName: "waveform").foregroundStyle(.cyan)
                Text("RGL Voice").font(.system(size: 30, weight: .heavy, design: .rounded))
                Spacer()
            }
            TextField("HTTPS command endpoint", text: $endpoint).textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
            Spacer()
            Button { voice.toggle() } label: {
                ZStack {
                    Circle().fill(RadialGradient(colors: [Color(red: 0.19, green: 0.39, blue: 0.47), Color(red: 0.04, green: 0.09, blue: 0.14)], center: .topLeading, startRadius: 0, endRadius: 220))
                    Circle().strokeBorder(.white.opacity(0.13), lineWidth: 1)
                    Image(systemName: voice.phase == .listening ? "waveform" : "mic.fill")
                        .font(.system(size: 78, weight: .medium)).foregroundStyle(.white, .cyan)
                }
                .frame(width: 212, height: 212)
                .shadow(color: .cyan.opacity(0.22), radius: 24)
            }
            .buttonStyle(.plain)
            .disabled(voice.phase == .preparing || voice.phase == .processing)
            .accessibilityLabel(voice.phase == .listening ? "Zakończ nagrywanie" : "Rozpocznij nagrywanie")
            Text(voice.status).font(.title2.bold())
            if !voice.transcript.isEmpty { Text(voice.transcript).foregroundStyle(.cyan).multilineTextAlignment(.center) }
            if !voice.result.isEmpty { Text(voice.result).multilineTextAlignment(.center).foregroundStyle(.secondary) }
            if voice.phase == .listening || voice.phase == .processing { Button("Anuluj") { voice.cancel() }.tint(.cyan) }
            Spacer()
            Text("RGL AI Lab · prywatny kanał Tailscale").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Color(red: 0.11, green: 0.14, blue: 0.16), Color(red: 0.03, green: 0.05, blue: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
        .onChange(of: scenePhase) { _, phase in if phase == .background { voice.cancel() } }
    }
}