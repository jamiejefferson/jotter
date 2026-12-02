import AppKit
import AVFoundation
import Foundation
import Speech

/// One side of a call, transcribed as it is heard. Audio goes in as it is captured and
/// finished phrases come out with their place on the meeting clock.
@available(macOS 26.0, *)
final class LiveTrack: @unchecked Sendable {
    struct Setup: @unchecked Sendable {
        let locale: Locale
        let format: AVAudioFormat
    }

    static func prepare(wanted: String = "en-GB") async throws -> Setup {
        let supported = await SpeechTranscriber.supportedLocales
        let candidates = [Locale(identifier: wanted), Locale(identifier: "en-GB"), Locale(identifier: "en-US")]
        guard let locale = candidates.first(where: { c in supported.contains { $0.identifier(.bcp47) == c.identifier(.bcp47) } })
        else { throw CaptureError(message: "No supported English locale.") }
        let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw CaptureError(message: "Apple's speech engine offered no audio format.")
        }
        return Setup(locale: locale, format: format)
    }

    private let setup: Setup
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var running: Task<Void, Never>?
    private var firstFedAt: Date?

    /// When the first audio arrived, so the caller can place this track on the meeting clock.
    var startedAt: Date? { lock.lock(); defer { lock.unlock() }; return firstFedAt }

    /// `onLine` gets the phrase's start and end in seconds from this track's first audio.
    init(_ setup: Setup, onLine: @escaping @Sendable (Double, Double, String) -> Void, onFailure: @escaping @Sendable (String) -> Void) {
        self.setup = setup
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        self.input = input
        let module = SpeechTranscriber(locale: setup.locale, preset: .timeIndexedProgressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .utility, modelRetention: .processLifetime))
        let format = setup.format
        running = Task {
            let collect = Task {
                do {
                    for try await r in module.results where r.isFinal {
                        let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { onLine(r.range.start.seconds, r.range.end.seconds, text) }
                    }
                } catch { onFailure(error.localizedDescription) }
            }
            do {
                try await analyzer.prepareToAnalyze(in: format)
                try await analyzer.start(inputSequence: stream)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch { onFailure(error.localizedDescription) }
            await collect.value
        }
    }

    /// Converts a buffer to the engine's format and queues it.
    func feed(_ buf: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        if firstFedAt == nil { firstFedAt = Date() }
        if converter == nil || converter?.inputFormat != buf.format {
            converter = AVAudioConverter(from: buf.format, to: setup.format)
        }
        guard let converter else { return }
        let ratio = setup.format.sampleRate / buf.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: setup.format, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * ratio) + 64) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buf
        }
        if error == nil, out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
    }

    /// Ends the audio and waits for the last words.
    func finish() async {
        input.finish()
        await running?.value
    }
}

/// The words of a meeting while it is still running: "You" from the microphone and "Call"
/// from everything the Mac plays. The saved audio and the transcript written after the call
/// do not depend on this, so a fault here cannot lose a meeting.
@MainActor
final class LiveTranscript: ObservableObject {
    struct Line: Identifiable, Equatable {
        let id: Int
        let start: Double
        var end: Double
        let who: String
        var text: String
    }

    @Published private(set) var lines: [Line] = []
    @Published private(set) var problem: String?
    @Published private(set) var running = false
    private var tracks: [Any] = []
    private var next = 0
    private var session = 0

    var words: Int { lines.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count } }
    var lastSpoken: Double { lines.last?.end ?? 0 }

    /// The transcript so far, in the form the notes model already reads.
    func text(upTo limit: Double = .infinity) -> String {
        lines.filter { $0.start <= limit }.map { "**\($0.who)** [\(Transcribe.clock($0.start))] \($0.text)" }.joined(separator: "\n\n")
    }

    /// Starts listening to the two writers of a recording that began at `startedAt`.
    func start(mic: TrackWriter?, call: TrackWriter?, startedAt: Date) {
        lines = []; problem = nil; next = 0
        session += 1
        let id = session
        guard #available(macOS 26.0, *) else { problem = "The live transcript needs macOS 26."; return }
        running = true
        Task {
            do {
                let setup = try await LiveTrack.prepare()
                guard id == self.session, self.running else { return }
                for (writer, who) in [(mic, "You"), (call, "Call")] {
                    guard let writer else { continue }
                    let box = TrackBox()
                    let track = LiveTrack(setup, onLine: { start, end, text in
                        let shift = box.track?.startedAt.map { $0.timeIntervalSince(startedAt) } ?? 0
                        Task { @MainActor in
                            guard id == self.session else { return }
                            self.add(start: start + shift, end: end + shift, who: who, text: text)
                        }
                    }, onFailure: { why in
                        Task { @MainActor in if id == self.session { self.problem = "The live transcript stopped: \(why)" } }
                    })
                    box.track = track
                    writer.tap = { [weak track] buf in track?.feed(buf) }
                    self.tracks.append(track)
                }
            } catch {
                if id == self.session { self.problem = "The live transcript could not start: \(error.localizedDescription)"; self.running = false }
            }
        }
    }

    @available(macOS 26.0, *)
    private final class TrackBox: @unchecked Sendable { weak var track: LiveTrack? }

    /// Phrases from one side join into a paragraph until the other side speaks or four seconds pass.
    func add(start: Double, end: Double, who: String, text: String) {
        if let i = lines.indices.last, lines[i].who == who, start - lines[i].end < 4, start >= lines[i].start {
            lines[i].text += " " + text
            lines[i].end = end
            return
        }
        let line = Line(id: next, start: start, end: end, who: who, text: text)
        next += 1
        // The two engines report at their own pace, so a phrase can arrive after a later one.
        let at = lines.lastIndex { $0.start <= start }.map { $0 + 1 } ?? 0
        lines.insert(line, at: at)
    }

    func stop() {
        running = false
        session += 1
        let old = tracks
        tracks = []
        if #available(macOS 26.0, *) {
            Task.detached { for t in old { await (t as? LiveTrack)?.finish() } }
        }
    }

    /// Fills the transcript from a saved one, for looking at a finished meeting.
    func load(transcript md: String) {
        lines = []; next = 0; problem = nil; running = false
        for l in md.components(separatedBy: "\n") where l.hasPrefix("**") {
            guard let close = l.range(of: "** ["), let end = l.range(of: "] ", range: close.upperBound..<l.endIndex) else { continue }
            let who = String(l[l.index(l.startIndex, offsetBy: 2)..<close.lowerBound])
            let parts = l[close.upperBound..<end.lowerBound].split(separator: ":").compactMap { Double($0) }
            let t = parts.reduce(0) { $0 * 60 + $1 }
            lines.append(Line(id: next, start: t, end: t, who: who, text: String(l[end.upperBound...])))
            next += 1
        }
    }
}

/// `Jotter --live-check <recording folder>`: sends a saved meeting through the live engine as
/// a stream and compares the words with the transcript written after the call.
enum LiveCheck {
    static func run(_ args: [String]) -> Bool {
        guard args.count > 2, args[1] == "--live-check" else { return false }
        guard #available(macOS 26.0, *) else { print("needs macOS 26"); return true }
        let folder = URL(fileURLWithPath: args[2])
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                let setup = try await LiveTrack.prepare()
                let t0 = Date()
                var total = 0
                for (file, who) in [("mic.m4a", "You"), ("call.m4a", "Call")] {
                    let url = folder.appendingPathComponent(file)
                    guard let audio = try? AVAudioFile(forReading: url), audio.length > 0 else { print("\(who): no audio"); continue }
                    let count = Counter()
                    let track = LiveTrack(setup, onLine: { s, _, text in count.add(text, at: s) }, onFailure: { print("\(who) FAILED: \($0)") })
                    let buf = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16384)!
                    while audio.framePosition < audio.length {
                        try audio.read(into: buf)
                        if buf.frameLength == 0 { break }
                        track.feed(buf)
                    }
                    await track.finish()
                    let secs = Double(audio.length) / audio.processingFormat.sampleRate
                    print("\(who): \(Int(secs)) s of audio, \(count.phrases) phrases, \(count.words) words, last phrase at \(Transcribe.clock(count.last))")
                    if let first = count.first { print("   first: \(first.prefix(100))") }
                    total += count.words
                }
                let saved = ((try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? "")
                    .components(separatedBy: "\n").filter { $0.hasPrefix("**") }
                    .joined(separator: " ").split(whereSeparator: \.isWhitespace).count
                print(String(format: "live: %d words in %.0f s. Transcript after the call: %d words (including speaker labels).", total, Date().timeIntervalSince(t0), saved))
            } catch { print("FAILED: \(error.localizedDescription)") }
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        return true
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var phrases = 0, words = 0, last = 0.0
        private(set) var first: String?
        func add(_ text: String, at: Double) {
            lock.lock(); defer { lock.unlock() }
            phrases += 1; words += text.split(whereSeparator: \.isWhitespace).count; last = max(last, at)
            if first == nil { first = text }
        }
    }
}

/// `Jotter --record-check <seconds>`: records a real meeting for a few seconds with the live
/// transcript and Jotter's side running, then stops and reports what each part did.
enum RecordCheck {
    static func run(_ args: [String]) -> Bool {
        guard args.count > 2, args[1] == "--record-check", let seconds = Double(args[2]) else { return false }
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            let r = Recorder()
            Deck.shared.recorder = r
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            guard auth == .authorized else { print("no microphone permission for this copy (status \(auth.rawValue)); nothing recorded"); return }
            r.start(.meeting, project: "")
            guard r.kind == .meeting else { print("did not start: \(r.message ?? "no reason given")"); return }
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
            print("live: running \(r.live.running), \(r.live.lines.count) lines, \(r.live.words) words\(r.live.problem.map { ", problem: \($0)" } ?? "")")
            for l in r.live.lines.prefix(4) { print("  \(l.who) \(Transcribe.clock(l.start)): \(l.text.prefix(80))") }
            print("jotter: next read \(r.companion.nextRead.map { "in \(Int($0.timeIntervalSinceNow)) s" } ?? "not scheduled")")
            r.stop()
            let limit = Date().addingTimeInterval(240)
            while (r.kind != nil || r.saving || r.transcribing || r.writingNotes) && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
            print("saved: \(r.last?.folder.path ?? "nothing")\nnote: \(r.last?.note?.path ?? "none")\(r.last?.warning.map { "\nwarning: \($0)" } ?? "")")
        }
        return true
    }
}
