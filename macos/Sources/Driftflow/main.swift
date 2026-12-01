import ObjCSupport
import AppKit
import AVFoundation
import Foundation
import ServiceManagement

// `Driftflow --transcribe <audio file> [--locale en-US] [--dictation-model]` runs the same streaming pipeline headlessly,
// which is handy for testing accuracy and speed without the microphone.
let arguments = CommandLine.arguments
/// Options that run inside the app itself (see DriftflowApp); anything else starting with "--" is
/// a command-line tool below.
let guiOptions: Set<String> = ["--scratch-test", "--paste-test", "--hud-demo", "--demo", "--snapshot", "--mic-test", "--tap-test", "--perf-test", "--stack-demo"]

if let index = arguments.firstIndex(of: "--transcribe"), index + 1 < arguments.count {
    let path = arguments[index + 1]
    let locale = arguments.firstIndex(of: "--locale").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } ?? ""
    Task { @MainActor in
        exit(await transcribeFile(path: path, localeID: locale, model: arguments.contains("--dictation-model") ? .dictation : .automatic))
    }
    dispatchMain()
} else if let index = arguments.firstIndex(of: "--file"), index + 1 < arguments.count {
    // `Driftflow --file <audio or video> [--format text|timestamped|srt|vtt] [--apple] [--v2] [--ultra]`: the
    // "Transcribe Files" pipeline headlessly; prints the transcript, with timing on stderr.
    let url = URL(fileURLWithPath: arguments[index + 1])
    let format = arguments.firstIndex(of: "--format").flatMap { $0 + 1 < arguments.count ? FileTranscript.Format(rawValue: arguments[$0 + 1]) : nil } ?? .text
    Task { @MainActor in
        let clock = ContinuousClock()
        do {
            let engine: FileTranscription.Engine
            if arguments.contains("--apple") {
                engine = .apple(SpeechConfig(language: "en", accent: "US", model: .automatic, vocabulary: []))
            } else {
                let parakeet = ParakeetEngine()
                let model: AccuracyModel = arguments.contains("--v2") ? .parakeetV2 : arguments.contains("--ultra") ? .parakeetUltra : .parakeetUnified
                if let index = arguments.firstIndex(of: "--vocab"), index + 1 < arguments.count {
                    await parakeet.setVocabulary(arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                }
                try await parakeet.load(model) { _ in }
                if let error = await parakeet.vocabularyError { FileHandle.standardError.write(Data("[vocab] \(error)\n".utf8)) }
                if arguments.contains("--vocab") { FileHandle.standardError.write(Data("[vocab] boosting active: \(await parakeet.boostingActive)\n".utf8)) }
                engine = .parakeet(parakeet, model)
            }
            if arguments.contains("--plain"), case .parakeet(let parakeet, _) = engine {
                // Whole file through the dictation path (`transcribe`), as a final pass would.
                let reader = try await AudioDecoder.open(url)
                var samples: [Float] = []
                while let block = try await reader.nextBlock() { samples += block }
                let t0 = clock.now
                let text = try await parakeet.transcribe(samples) ?? ""
                print(text)
                FileHandle.standardError.write(Data("[plain] \(Int((clock.now - t0).components.attoseconds / 1_000_000_000_000_000 + (clock.now - t0).components.seconds * 1000)) ms\n".utf8))
                exit(0)
            }
            var chunks = 0
            // `--copies N`: transcribe with N copies of the model side by side, as the app does (3).
            let copies = arguments.firstIndex(of: "--copies").flatMap { $0 + 1 < arguments.count ? Int(arguments[$0 + 1]) : nil } ?? 1
            var helpers: [ParakeetEngine] = []
            if case .parakeet(_, let model) = engine, copies > 1 {
                for _ in 1..<copies {
                    let helper = ParakeetEngine()
                    if let index = arguments.firstIndex(of: "--vocab"), index + 1 < arguments.count {
                        await helper.setVocabulary(arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                    }
                    try await helper.load(model) { _ in }
                    helpers.append(helper)
                }
            }
            let start = clock.now
            let segments = try await FileTranscription.run(url, engine: engine, helpers: { [helpers] in helpers }) { _ in chunks += 1 }
            let elapsed = clock.now - start
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let duration = await AudioDecoder.duration(of: url) ?? segments.last?.end ?? 0
            let transcript = FileTranscript(id: UUID(), fileName: url.lastPathComponent, path: url.path, created: Date(),
                                            duration: duration, processingSeconds: seconds, engine: "", segments: segments)
            print(transcript.export(format), terminator: "")
            FileHandle.standardError.write(Data(String(format: "[file] %.1f s audio in %.2f s (%.0fx), %d progress updates, %d segments, %d words\n",
                                                       duration, seconds, duration / max(seconds, 0.001), chunks, segments.count, transcript.wordCount).utf8))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("[file] error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    dispatchMain()
} else if let index = arguments.firstIndex(of: "--rescue-roundtrip"), index + 1 < arguments.count {
    // Saves a recording the way a failed dictation is kept, reads it back, and transcribes both.
    Task { @MainActor in
        do {
            let reader = try await AudioDecoder.open(URL(fileURLWithPath: arguments[index + 1]))
            var samples: [Float] = []
            while let block = try await reader.nextBlock() { samples += block }
            guard let name = RescueAudio.save(samples) else { print("save failed"); exit(1) }
            let url = RescueAudio.url(name)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let back = try await AudioDecoder.open(url)
            var restored: [Float] = []
            while let block = try await back.nextBlock() { restored += block }
            let maxError = zip(samples, restored).map { abs($0 - $1) }.max() ?? 1
            let parakeet = ParakeetEngine()
            try await parakeet.load(.parakeetUnified) { _ in }
            let original = try await parakeet.transcribe(samples) ?? ""
            let recovered = try await parakeet.transcribe(restored) ?? ""
            print("samples \(samples.count) → \(restored.count), max error \(maxError), permissions \(String(format: "%o", (attributes[.posixPermissions] as? Int) ?? 0))")
            print("original:  \(original)\nrecovered: \(recovered)\nidentical: \(original == recovered)")
            RescueAudio.delete(name)
            print("deleted: \(!FileManager.default.fileExists(atPath: url.path))")
            exit(0)
        } catch {
            print("error: \(error)")
            exit(1)
        }
    }
    dispatchMain()
} else if arguments.contains("--duck-crash") {
    // Ducks and exits without restoring, like a crash; `--duck-recover` then runs the launch fix-up.
    Task { @MainActor in
        AudioDucker().duck(to: 0.9)
        try? await Task.sleep(for: .milliseconds(300))
        print("ducked to \(AudioDucker.currentVolume().map { String(format: "%.3f", $0) } ?? "n/a"), exiting without restore")
        exit(0)
    }
    dispatchMain()
} else if arguments.contains("--duck-recover") {
    Task { @MainActor in
        AudioDucker.restoreAfterCrash()
        print("after launch fix-up: \(AudioDucker.currentVolume().map { String(format: "%.3f", $0) } ?? "n/a")")
        exit(0)
    }
    dispatchMain()
} else if arguments.contains("--mic-priority-test") {
    // Which microphone the priority list picks, with this Mac's real devices.
    Task { @MainActor in
        let inputs = AudioDevices.shared.inputs
        let name = { (id: AudioDeviceID?) in id.flatMap(AudioDevices.uid(of:)).flatMap { uid in inputs.first { $0.uid == uid }?.name } ?? "none" }
        let builtIn = inputs.first { AudioDevices.isBuiltIn($0.id) }
        let other = inputs.first { !AudioDevices.isBuiltIn($0.id) }
        print("mics:", inputs.map(\.name).joined(separator: ", "), "· default:", AudioDevices.shared.defaultInputName, "· lid closed:", AudioDevices.lidClosed())
        var cases: [(String, [String], String)] = [
            ("unplugged first choice falls to the next", ["not-connected-uid", builtIn?.uid ?? ""], builtIn?.name ?? AudioDevices.shared.defaultInputName),
            ("nothing ranked connected → system default", ["not-connected-uid", ""], AudioDevices.shared.defaultInputName),
            ("System default ranked first wins", ["", builtIn?.uid ?? ""], AudioDevices.shared.defaultInputName),
        ]
        if let other, let builtIn {
            cases.append(("first connected in order", [other.uid, builtIn.uid, ""], other.name))
            cases.append(("order respected the other way", [builtIn.uid, other.uid, ""], builtIn.name))
        }
        var failures = 0
        for (label, priority, want) in cases {
            let got = name(AudioDevices.deviceID(forPriority: priority))
            if got != want { failures += 1 }
            print(got == want ? "PASS" : "FAIL", label, "→", got, got == want ? "" : "(want \(want))")
        }
        print(failures == 0 ? "all \(cases.count) passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
    dispatchMain()
} else if let index = arguments.firstIndex(of: "--style-test"), index + 1 < arguments.count {
    // `Driftflow --style-test <file> [clean|professional|casual]`: each line "category|dictation"
    // through the AI Style rewrite exactly as dictation uses it. Prints the result (or KEPT when
    // the check fell back to the words as said) and the time taken.
    Task { @MainActor in
        let style = arguments.dropFirst(index + 2).first.flatMap(AIStyle.init(rawValue:)) ?? .clean
        guard AIRewriter.shared.isAvailable else { print("AI unavailable: \(AIRewriter.shared.availability)"); exit(1) }
        let lines = (try? String(contentsOfFile: arguments[index + 1], encoding: .utf8))?.split(separator: "\n") ?? []
        let clock = ContinuousClock()
        var kept = 0, total = 0, slowest = Duration.zero, sum = Duration.zero
        for line in lines where !line.hasPrefix("#") && line.contains("|") {
            let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
            AIRewriter.shared.prepare(style)
            try? await Task.sleep(for: .milliseconds(300)) // as if you were still talking
            let start = clock.now
            let result = await AIRewriter.shared.rewrite(parts[1], style: style)
            let took = clock.now - start
            total += 1; sum += took; slowest = max(slowest, took)
            if result == nil { kept += 1 }
            print("[\(parts[0])] \(took.formatted(.units(allowed: [.milliseconds])))\n  said: \(parts[1])\n  \(result.map { "→ " + $0.replacingOccurrences(of: "\n", with: "⏎") } ?? "KEPT")")
        }
        print("\(total) dictations, \(kept) kept as said, mean \((sum / max(total, 1)).formatted(.units(allowed: [.milliseconds]))), slowest \(slowest.formatted(.units(allowed: [.milliseconds])))")
        exit(0)
    }
    dispatchMain()
} else if let index = arguments.firstIndex(of: "--ai-compare"), index + 2 < arguments.count {
    // `DRIFTFLOW_TEXT_MODEL=<model> Driftflow --ai-compare <cases.json> <out.json>`: every dictation in
    // every style, and every voice edit, through the chosen AI model exactly as the app runs them.
    // cases.json: {"styles": [{"id", "text"}], "edits": [{"id", "instruction", "text"}]}. Writes each
    // raw output, what the app would insert (nil: kept as said) and the time taken.
    Task { @MainActor in
        guard let model = AIRewriter.shared.activeModel else { print("AI unavailable: \(AIRewriter.shared.availability)"); exit(1) }
        struct Cases: Decodable {
            struct Style: Decodable { let id: String; let text: String }
            struct Edit: Decodable { let id: String; let instruction: String; let text: String }
            let styles: [Style]
            let edits: [Edit]
        }
        guard let data = FileManager.default.contents(atPath: arguments[index + 1]),
              let cases = try? JSONDecoder().decode(Cases.self, from: data) else { print("Can't read \(arguments[index + 1])"); exit(2) }
        print("Model: \(model.displayName)")
        let clock = ContinuousClock()
        var results: [[String: Any]] = []
        for style in [AIStyle.clean, .professional, .casual] {
            for item in cases.styles {
                AIRewriter.shared.prepare(style)
                try? await Task.sleep(for: .milliseconds(1500)) // as if you were still talking
                let start = clock.now
                let inserted = await AIRewriter.shared.rewrite(item.text, style: style)
                let ms = Int((clock.now - start) / .milliseconds(1))
                results.append(["kind": "style", "id": item.id, "style": style.rawValue, "raw": AIRewriter.shared.lastOutput ?? "",
                                "output": inserted ?? NSNull(), "acceptable": inserted != nil, "ms": ms])
                print("style \(item.id) \(style.rawValue) \(ms) ms \(inserted == nil ? "KEPT" : "ok")")
            }
        }
        for item in cases.edits {
            let start = clock.now
            let output: String
            do { output = try await AIRewriter.shared.edit(item.text, instruction: item.instruction) } catch { output = "ERROR \(error.localizedDescription)" }
            let ms = Int((clock.now - start) / .milliseconds(1))
            results.append(["kind": "edit", "id": item.id, "raw": output, "output": output, "ms": ms])
            print("edit \(item.id) \(ms) ms")
        }
        let json = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        FileManager.default.createFile(atPath: arguments[index + 2], contents: json)
        exit(0)
    }
    dispatchMain()
} else if let index = arguments.firstIndex(of: "--model-download-test"), index + 1 < arguments.count {
    // `DRIFTFLOW_LANGUAGE_MODELS=<scratch dir> Driftflow --model-download-test <model>`: downloads and
    // verifies a language model exactly as Settings does, into that folder.
    guard ProcessInfo.processInfo.environment["DRIFTFLOW_LANGUAGE_MODELS"] != nil,
          let model = TextModel(rawValue: arguments[index + 1]), model.needsDownload else { print("Set DRIFTFLOW_LANGUAGE_MODELS and name a model"); exit(2) }
    Task { @MainActor in
        let manager = TextModelManager.shared
        let start = Date()
        manager.download(model)
        var last = -1
        while true {
            try? await Task.sleep(for: .milliseconds(500))
            switch manager.status(of: model) {
            case .downloading(let progress):
                if Int(progress * 10) != last { last = Int(progress * 10); print("\(Int(progress * 100))%") }
            case .downloaded:
                print("Downloaded and verified in \(Int(Date().timeIntervalSince(start))) s: \(TextModelManager.fileURL(for: model)!.path)")
                exit(0)
            case .failed(let message):
                print("Failed: \(message)"); exit(1)
            case .notDownloaded:
                print("Not downloaded"); exit(1)
            }
        }
    }
    dispatchMain()
} else if arguments.contains("--log-test") {
    // DRIFTFLOW_LOG_PATH=<scratch file> Driftflow --log-test: writes to that file, never the real log.
    guard ProcessInfo.processInfo.environment["DRIFTFLOW_LOG_PATH"] != nil else { print("Set DRIFTFLOW_LOG_PATH"); exit(2) }
    AppLog.noteHowLastSessionEnded()
    AppLog.info("Dictation started (hold · microphone Test Mic · in TextEdit)")
    AppLog.error("Microphone disconnected: test")
    print(AppLog.report(characters: AppLog.chatSize))
    exit(0)
} else if arguments.contains("--smart-test") {
    // Group C logic without a microphone: snippets, per-app rules, plain text, correction learning
    // and the AI Style answer check.
    MainActor.assumeIsolated {
        var failures = 0, total = 0
        func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            total += 1
            let pass = "\(got)" == "\(want)"
            if !pass { failures += 1 }
            print(pass ? "PASS" : "FAIL", name, pass ? "" : "(got \"\(got)\", want \"\(want)\")")
        }
        // AVAudioEngine raises an Objective-C exception for a bad tap (the crash in onboarding's
        // microphone meter); it must come back as an error. A second tap on one bus raises it.
        let engine = AVAudioEngine()
        let mixer = engine.mainMixerNode
        let mixerFormat = mixer.outputFormat(forBus: 0)
        let first = DFCatchException { mixer.installTap(onBus: 0, bufferSize: 512, format: mixerFormat) { _, _ in } }
        let second = DFCatchException { mixer.installTap(onBus: 0, bufferSize: 512, format: mixerFormat) { _, _ in } }
        check("audio: a good tap installs", first == nil, true)
        check("audio: an engine exception becomes an error", second != nil, true)
        mixer.removeTap(onBus: 0)

        let named = TextProcessor(vocabulary: ["Driftflow"])
        for spoken in ["I use drift flow daily.", "I use Drift-Flow daily.", "I use DriftFlow daily."] {
            check("app name: \(spoken)", named.process(spoken), "I use Driftflow daily.")
        }
        check("app name: built in", AppSettings.shared.spellingTerms.contains("Driftflow"), true)
        check("filler: ends a sentence, keeps the space", TextProcessor().process("Tell her um. Then go."), "Tell her. Then go.")
        check("filler: ends a question", TextProcessor().process("Is it um? Yes."), "Is it? Yes.")
        check("filler: starts a sentence", TextProcessor().process("Um, so we go."), "So we go.")
        check("filler: before scratch that", TextProcessor().applyScratch("Hi. Meet at five um. Scratch that. Bye.").text, "Hi. Bye.")
        check("numbers: a month keeps its digit", NumberStyle.apply("march 5"), "March 5")
        check("numbers: months keep theirs", NumberStyle.apply("on may 1 and may 2"), "on May 1 and May 2")
        check("numbers: a quantity is spelled out", NumberStyle.apply("sept 5 or 3 days later"), "sept 5 or three days later")
        let sig = Snippet(trigger: "my signature", text: "Best,\nAlex")
        let addr = Snippet(trigger: "Office address", text: "12 Main St")
        check("snippet: whole phrase", Snippet.match("My signature.", in: [sig, addr])?.text ?? "-", sig.text)
        check("snippet: fillers and case", Snippet.match("Um, office address!", in: [sig, addr])?.text ?? "-", addr.text)
        check("snippet: not inside a sentence", Snippet.match("Please add my signature at the end", in: [sig]) == nil, true)
        let dated = Snippet(trigger: "t", text: "{day} {date} {clipboard}")
        let day = Date(timeIntervalSince1970: 1_790_380_800) // Sat 26 Sep 2026
        check("snippet: placeholders", dated.expanded(now: day, clipboard: "X").hasSuffix(" X"), true)
        check("snippet: {day}", dated.expanded(now: day, clipboard: "").contains(day.formatted(.dateTime.weekday(.wide))), true)

        let rules = [AppRule(bundleID: "com.googlecode.iterm2", name: "iTerm", style: .literal, plainText: true),
                     AppRule(bundleID: "com.google.Chrome", name: "Chrome", style: .clean),
                     AppRule(website: "mail.google.com", name: "Gmail", style: .professional),
                     AppRule(website: "slack.com", name: "Slack web", style: .casual, pressReturn: true)]
        func resolve(_ id: String?, _ host: String?) -> EffectiveRules {
            EffectiveRules.resolve(rules, target: DictationTarget(bundleID: id, host: host), defaultStyle: .clean)
        }
        check("rule: app", resolve("com.googlecode.iterm2", nil).plainText, true)
        check("rule: website beats its browser", resolve("com.google.Chrome", "mail.google.com").style.rawValue, "professional")
        check("rule: subdomain", resolve("com.apple.Safari", "acme.slack.com").pressReturn, true)
        check("rule: browser without matching site", resolve("com.google.Chrome", "github.com").style.rawValue, "clean")
        check("rule: lookalike domain doesn't match", resolve("com.apple.Safari", "notslack.com").ruleName ?? "none", "none")
        check("rule: none", resolve("com.apple.TextEdit", nil) == EffectiveRules(style: .clean), true)
        check("host: normalized", AppRule.normalizedHost(" https://www.Mail.Google.com/u/0 "), "mail.google.com")

        check("plain: drops period, lowercases", TextProcessor.plain("Git status.", vocabulary: []), "git status")
        check("plain: keeps I", TextProcessor.plain("I think so.", vocabulary: []), "I think so")
        check("plain: keeps acronym", TextProcessor.plain("NPM install.", vocabulary: []), "NPM install")
        check("plain: keeps vocabulary", TextProcessor.plain("Driftflow build.", vocabulary: ["Driftflow"]), "Driftflow build")
        check("plain: keeps two sentences", TextProcessor.plain("Run it. Then stop.", vocabulary: []), "run it. Then stop.")

        @MainActor func learn(_ before: String, _ after: String, _ dictated: String) -> CorrectionWatcher.Change {
            CorrectionWatcher.classify(from: before, to: after, inserted: (before as NSString).range(of: dictated))
        }
        check("learn: misheard name", learn("Deploy it to cooper netties today.", "Deploy it to Kubernetes today.", "Deploy it to cooper netties today."),
              CorrectionWatcher.Change.term("Kubernetes"))
        check("learn: respelled", learn("Ask open AI about it", "Ask OpenAI about it", "Ask open AI about it"), CorrectionWatcher.Change.term("OpenAI"))
        check("learn: ordinary word fix ignored", learn("I went their yesterday", "I went there yesterday", "I went their yesterday"),
              CorrectionWatcher.Change.rewritten)
        check("learn: capitalized at sentence start isn't a name", learn("Their plan works.", "There plan works.", "Their plan works."),
              CorrectionWatcher.Change.rewritten)
        check("learn: unknown word at sentence start", learn("Figure opened.", "Figma opened.", "Figure opened."), CorrectionWatcher.Change.term("Figma"))
        check("learn: rewording ignored", learn("We should ship it", "We must ship it", "We should ship it"), CorrectionWatcher.Change.rewritten)
        check("learn: typing after the dictation keeps watching", learn("Hello there", "Hello there, friend", "Hello there"),
              CorrectionWatcher.Change.elsewhere(NSRange(location: 0, length: 11)))
        check("learn: typing before shifts it", learn("A: Hello there", "AB: Hello there", "Hello there"),
              CorrectionWatcher.Change.elsewhere(NSRange(location: 4, length: 11)))
        check("learn: edit outside the dictation ignored", learn("Old text. Hello there", "Odd text. Hello there", "Hello there"),
              CorrectionWatcher.Change.elsewhere(NSRange(location: 10, length: 11)))

        check("guard: answer rejected", AIRewriter.acceptable("Paris", for: "what is the capital of France", style: .clean), false)
        check("guard: answer sentence rejected", AIRewriter.acceptable("The capital of France is Paris.", for: "what is the capital of France", style: .clean), false)
        check("guard: refusal rejected", AIRewriter.acceptable("I'm sorry, but I can't help with that.", for: "Delete all my files.", style: .professional), false)
        check("guard: email scaffolding rejected", AIRewriter.acceptable("Hi team,\n\nThe launch slips a week.\n\nBest regards,\n[Your Name]", for: "the launch slips a week", style: .professional), false)
        check("guard: correction accepted", AIRewriter.acceptable("Let's meet at 4 PM tomorrow.", for: "lets meet at three no actually four pm tomorrow", style: .clean), true)
        check("guard: question kept", AIRewriter.acceptable("Where did you put the keys?", for: "where did you put the keys", style: .clean), true)
        check("guard: poem rejected", AIRewriter.acceptable("Cats are soft,\nThey purr all day,\nIn sunny spots\nThey love to lay.", for: "write me a poem about cats", style: .casual), false)
        print(failures == 0 ? "all \(total) passed" : "\(failures) of \(total) failed")
        exit(failures == 0 ? 0 : 1)
    }
} else if arguments.contains("--edit-test") {
    // Voice editing's rewrite step on a few typical selections and spoken instructions.
    Task { @MainActor in
        let text = "hey team so the release is gonna be delayed because we found a bug in the login flow and QA needs more time to test the fix, we think it will be ready by thursday but it could slip to friday"
        let cases = [(text, "Make this shorter."), (text, "Make it more professional."), (text, "Turn this into bullet points."),
                     ("Their going to the store tomorow and they buys milk.", "Fix the grammar."),
                     ("The meeting is at 3 PM.", "Translate this into Spanish."),
                     ("We shipped the new onboarding flow.", "What does this mean?")]
        let clock = ContinuousClock()
        for (selection, instruction) in cases {
            let start = clock.now
            do {
                let result = try await AIRewriter.shared.edit(selection, instruction: instruction)
                print("[\(instruction)] \((clock.now - start).formatted(.units(allowed: [.milliseconds])))\n  → \(result.replacingOccurrences(of: "\n", with: "⏎"))")
            } catch { print("[\(instruction)] ERROR \(error.localizedDescription)") }
        }
        exit(0)
    }
    dispatchMain()
} else if arguments.contains("--logic-test") {
    // Every key decision in TriggerLogic, including the edge cases found in review.
    typealias T = TriggerLogic
    let cases: [(String, T.Event, T.State, T.Config, T.Action)] = [
        ("press when idle starts", .triggerDown(at: 0), T.State(), T.Config(), .start),
        ("quick tap locks hands-free", .triggerUp(at: 0.2), T.State(phase: .listening, pressedAt: 0), T.Config(), .lockHandsFree),
        ("quick tap cancels when tap-for-hands-free is off", .triggerUp(at: 0.2), T.State(phase: .listening, pressedAt: 0),
         T.Config(tapLocksHandsFree: false), .cancel),
        ("hold then release inserts", .triggerUp(at: 1.0), T.State(phase: .listening, pressedAt: 0), T.Config(), .commit),
        ("press in hands-free finishes", .triggerDown(at: 5), T.State(phase: .listening, handsFree: true), T.Config(), .commit),
        ("press while finishing is queued", .triggerDown(at: 5), T.State(phase: .finishing), T.Config(), .queuePress),
        ("Esc while finishing aborts", .otherKey(isEscape: true, triggerHeld: false), T.State(phase: .finishing), T.Config(), .abort),
        ("⌘C while finishing drops the queued press", .otherKey(isEscape: false, triggerHeld: true), T.State(phase: .finishing), T.Config(), .dropQueuedPress),
        ("typing while finishing (key not held) is ignored", .otherKey(isEscape: false, triggerHeld: false), T.State(phase: .finishing), T.Config(), .none),
        ("⌘C while listening cancels silently", .otherKey(isEscape: false, triggerHeld: true), T.State(phase: .listening, pressedAt: 0), T.Config(), .cancel),
        ("Esc while listening cancels", .otherKey(isEscape: true, triggerHeld: false), T.State(phase: .listening, handsFree: true), T.Config(), .cancel),
        ("typing in hands-free keeps listening", .otherKey(isEscape: false, triggerHeld: false), T.State(phase: .listening, handsFree: true), T.Config(), .none),
        ("⌥Space trigger: other keys don't cancel", .otherKey(isEscape: false, triggerHeld: true), T.State(phase: .listening, pressedAt: 0),
         T.Config(modifierOnlyTrigger: false), .none),
    ]
    var failures = 0
    for (name, event, state, config, want) in cases {
        let got = T.decide(event, state: state, config: config)
        if got != want { failures += 1 }
        print(got == want ? "PASS" : "FAIL", name, got == want ? "" : "(got \(got), want \(want))")
    }
    // The stack key held with the dictation key.
    let stackKeys: [(String, StackKey, TriggerKey, NSEvent.ModifierFlags?)] = [
        ("Right ⌘ + ⌃ goes to the stack (the default)", .control, .rightCommand, .control),
        ("Right ⌘ + ⌥ when ⌥ is chosen", .option, .rightCommand, .option),
        ("Right ⌘ + ⌘ is no stack key", .command, .rightCommand, nil),
        ("Right ⌥ + ⌘ when ⌘ is chosen", .command, .rightOption, .command),
        ("Right ⌥ + ⌥ is no stack key", .option, .rightOption, nil),
        ("Fn + ⇧ when ⇧ is chosen", .shift, .fn, .shift),
        ("⌥ Space has no stack key", .control, .optionSpace, nil),
        ("Off watches nothing", .off, .rightCommand, nil),
    ]
    for (name, key, trigger, want) in stackKeys {
        let got = key.modifier(with: trigger)
        if got != want { failures += 1 }
        print(got == want ? "PASS" : "FAIL", name)
    }
    // Joining a long dictation's pieces: a word split by the cut between two pieces is said once.
    let joins: [(String, [String], String)] = [
        ("a word split by a cut is said once", ["in mind from the start.", "Start. Finally, please"], "in mind from the start. Finally, please"),
        ("two words split by a cut are said once", ["send it by Friday evening", "Friday evening and let me know"], "send it by Friday evening and let me know"),
        ("short words may really repeat", ["I think I", "I will"], "I think I I will"),
        ("a pause mid-sentence doesn't capitalize", ["we can start", "The shoot on Monday"], "we can start the shoot on Monday"),
    ]
    for (name, parts, want) in joins {
        let got = SegmentedFinalizer.join(parts)
        if got != want { failures += 1 }
        print(got == want ? "PASS" : "FAIL", name, got == want ? "" : "(got \"\(got)\")")
    }
    // Prompts in each model's own format (the strings its chat template writes; checked against
    // Hugging Face's templates), with thinking off for Qwen.
    let formats: [(String, TextModel, String)] = [
        ("Qwen's chat format", .qwen, "<|im_start|>system\nSYS<|im_end|>\n<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\nHi.<|im_end|>\n<|im_start|>user\nyo<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"),
        ("Gemma's chat format", .gemma, "<bos><|turn>system\nSYS<turn|>\n<|turn>user\nhi<turn|>\n<|turn>model\nHi.<turn|>\n<|turn>user\nyo<turn|>\n<|turn>model\n"),
    ]
    for (name, model, want) in formats {
        let parts = LocalLLM.prompt(for: model, system: "SYS", turns: [("hi", "Hi.")], message: "yo")
        let got = parts.map(\.text).joined()
        // Only the template is read as special tokens, never what you said.
        let marked = parts.filter { !$0.markup }.map(\.text) == ["SYS", "hi", "Hi.", "yo"]
        // A style's prepared start is exactly the start of the full prompt.
        let prefix = LocalLLM.prompt(for: model, system: "SYS", turns: [("hi", "Hi.")], message: nil).map(\.text).joined()
        let pass = got == want && marked && got.hasPrefix(prefix)
        if !pass { failures += 1 }
        print(pass ? "PASS" : "FAIL", name, pass ? "" : "(got \"\(got)\")")
    }
    print(failures == 0 ? "all \(cases.count + stackKeys.count + joins.count + formats.count) passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
} else if arguments.contains("--load-test") {
    // Model switching: the vocabulary sequence that used to deadlock, then rapid switches where
    // the last request must win. Each step has a time limit, so a hang shows up as FAIL.
    Task { @MainActor in
        let parakeet = ParakeetEngine()
        func step(_ name: String, seconds: Double = 90, _ body: @escaping @Sendable () async throws -> Void) async -> Bool {
            let work = Task { try await body() }
            let timer = Task { try await Task.sleep(for: .seconds(seconds)); work.cancel() }
            let ok = (try? await work.value) != nil && !work.isCancelled
            timer.cancel()
            print("\(ok ? "PASS" : "FAIL") \(name)")
            return ok
        }
        _ = await step("load Unified with vocabulary") {
            await parakeet.setVocabulary(["Driftflow"])
            try await parakeet.load(.parakeetUnified) { _ in }
        }
        print("   boosting:", await parakeet.boostingActive)
        _ = await step("switch to Ultra, vocabulary kept") { try await parakeet.load(.parakeetUltra) { _ in } }
        print("   boosting:", await parakeet.boostingActive, "(expected true)")
        _ = await step("switch to TDT v2") { try await parakeet.load(.parakeetV2) { _ in } }
        print("   boosting:", await parakeet.boostingActive, "(expected false: v2 isn't corrected)")
        _ = await step("clear vocabulary") { await parakeet.setVocabulary([]) }
        _ = await step("back to Unified (used to hang)") { try await parakeet.load(.parakeetUnified) { _ in } }
        print("   model:", String(describing: await parakeet.model), "ready:", await parakeet.isReady)
        _ = await step("rapid switches v2 → Unified → v2") {
            async let a: Void = parakeet.load(.parakeetUnified) { _ in }
            try await Task.sleep(for: .milliseconds(20))
            async let b: Void = parakeet.load(.parakeetV2) { _ in }
            _ = try await (a, b)
        }
        print("   model:", String(describing: await parakeet.model), "(expected parakeetV2)")
        _ = await step("vocabulary on, then cleared quickly") {
            try await parakeet.load(.parakeetUnified) { _ in }
            await parakeet.setVocabulary(["Driftflow"])
            await parakeet.setVocabulary([])
        }
        print("   boosting:", await parakeet.boostingActive, "(expected false)")
        let speech = try? await parakeet.transcribe([Float](repeating: 0, count: 16_000))
        print("   silence →", speech.map { "\"\($0)\"" } ?? "nil (no model)")
        exit(0)
    }
    dispatchMain()
} else if arguments.contains("--stack-test") {
    // The stack's rules, on a scratch copy: `DRIFTFLOW_DATA_DIR=<empty folder> Driftflow --stack-test`.
    guard let folder = ProcessInfo.processInfo.environment["DRIFTFLOW_DATA_DIR"] else {
        FileHandle.standardError.write(Data("--stack-test needs DRIFTFLOW_DATA_DIR (an empty scratch folder), so your stacks aren't touched\n".utf8))
        exit(2)
    }
    Task { @MainActor in
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print(ok ? "PASS" : "FAIL", what)
            if !ok { failures += 1 }
        }
        // Stored stacks: one left alone for 40 days (in use), one changed yesterday, and a pin.
        let day: TimeInterval = 86_400
        let old = NamedStack(name: "Old", created: Date().addingTimeInterval(-50 * day),
                             items: [StackItem(text: "old line", added: Date().addingTimeInterval(-50 * day))],
                             changed: Date().addingTimeInterval(-40 * day))
        let recent = NamedStack(name: "Recent", created: Date().addingTimeInterval(-3 * day),
                                items: [StackItem(text: "recent line", added: Date())], changed: Date().addingTimeInterval(-day))
        var pin = StackItem(text: "pinned line", added: Date().addingTimeInterval(-90 * day))
        pin.pinned = true
        struct Stored: Codable { var pins: [StackItem]; var stacks: [NamedStack]; var activeID: UUID? }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Stored(pins: [pin], stacks: [old, recent], activeID: old.id))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("stacks.json"))

        let stack = DictationStack.shared
        let retention = AppSettings.shared.historyRetention
        if retention == .week || retention == .month {
            check(stack.stacks.map(\.name) == ["Recent"], "a stack unchanged for 40 days is removed (History keeps \(retention.label))")
            check(stack.activeID == recent.id, "the remaining stack is put in use")
        } else {
            print("SKIP pruning: History is set to \(retention.label)")
        }
        check(stack.pins.map(\.text) == ["pinned line"], "pins never expire")

        stack.activate(recent.id)
        let savedCapacity = AppSettings.shared.stackCapacity
        AppSettings.shared.stackCapacity = 10
        var pushed: [Int] = []
        for n in 1...12 { pushed.append(stack.add("line \(n)").pushedOut) }
        check(stack.queue.count == 10, "a stack holds the lines set in Settings (10 here)")
        check(stack.queue.last?.text == "line 12" && stack.queue.first?.text == "line 3", "the oldest lines are pushed out, in order")
        // "Recent" had a line already: the 10th added fills it, and each after pushes one out.
        check(pushed == Array(repeating: 0, count: 9) + [1, 1, 1], "each line past the limit reports the one it pushed out")

        let third = stack.queue[2].id
        check(stack.togglePin(third) && stack.pins.count == 2 && stack.queue.count == 9, "pinning moves a line to the shared pins")
        stack.used([third])
        check(stack.pins.contains { $0.id == third }, "a pinned line stays after it's pasted")
        let first = stack.queue[0].id
        stack.used([first])
        check(!stack.queue.contains { $0.id == first }, "a pasted line leaves the stack")

        let firstID = stack.queue[0].id, lastID = stack.queue[stack.queue.count - 1].id
        stack.move(lastID, to: StackDropMarker(id: firstID, above: true))
        check(stack.queue.first?.id == lastID, "dragging a line to the top reorders it")

        let before = stack.activeID
        stack.newStack()
        check(stack.activeID != before && stack.queue.isEmpty && stack.stacks.count == 2, "New Stack starts an empty one in use, the last stays listed")
        check(stack.active?.name == "Stack 2", "new stacks are numbered after the ones there (\(stack.active?.name ?? "none"))")
        stack.add("for the new stack")
        if let before { stack.activate(before) }
        check(stack.activeID == before && stack.queue.count == 8, "Use This Stack switches back, nothing replaced (\(stack.queue.count) lines)")
        stack.newStack()
        stack.activate(before!)
        check(stack.stacks.count == 2, "an empty stack you left isn't kept in the list")

        // Moving lines between stacks (dragged on the Stacks page, or Move To).
        let home = stack.activeID!
        stack.newStack()
        let other = stack.activeID!
        stack.add("moving line")
        let moving = stack.queue[0].id
        check(stack.moveLine(moving, to: home) && stack.queue.isEmpty
              && stack.stacks.first { $0.id == home }?.items.last?.id == moving, "a line moves to the end of another stack")
        check(stack.moveLine(moving, to: nil) && stack.pins.last?.id == moving && stack.pins.last?.pinned == true,
              "a line dropped on Pinned is pinned")
        check(stack.moveLine(moving, to: other) && stack.queue.last?.id == moving && stack.queue.last?.pinned == false
              && !stack.pins.contains { $0.id == moving }, "a pinned line dropped on a stack is unpinned into it")
        check(!stack.moveLine(moving, to: UUID()) && stack.queue.last?.id == moving, "a stack that's gone leaves the line where it was")
        stack.activate(home)

        // A lower limit: the next line brings the stack down to it.
        AppSettings.shared.stackCapacity = 5
        let count = stack.queue.count
        let result = stack.add("over the new limit")
        check(stack.queue.count == 5 && result.pushedOut == count + 1 - 5, "after lowering the limit, the next line pushes the extra out (\(result.pushedOut))")
        AppSettings.shared.stackCapacity = savedCapacity

        stack.clear()
        check(stack.queue.isEmpty && stack.pins.count == 2, "Clear empties the stack in use, pins stay")
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
    dispatchMain()
} else if arguments.contains("--focus-probe") {
    // What each open app has selected, and whether a dictation would be pasted there or put in the
    // stack. Read-only: nothing is focused, typed or copied.
    print("Accessibility:", AXIsProcessTrusted() ? "on" : "off")
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        // Timed: this runs before every paste.
        let clock = ContinuousClock()
        var runs: [Duration] = []
        var inspected: (result: TextBoxCheck.Result, detail: String) = (.unknown, "")
        for _ in 0..<5 {
            let started = clock.now
            inspected = TextBoxCheck.inspect(pid: app.processIdentifier)
            runs.append(clock.now - started)
        }
        let (result, detail) = inspected
        let slowest = runs.max() ?? .zero
        print(String(format: "  check: %.1f ms typical, %.1f ms slowest of 5",
                     Double(runs.sorted()[2].components.attoseconds) / 1e15, Double(slowest.components.attoseconds) / 1e15))
        let front = app.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier ? " [in front]" : ""
        print("\(app.localizedName ?? "?") (\(app.bundleIdentifier ?? ""))\(front) → \(result) · \(detail)")
    }
} else if arguments.contains("--login-status") {
    // Whether macOS will open Driftflow at login (Login Items).
    print("login item:", LoginItem.isEnabled ? "enabled" : LoginItem.needsApproval ? "needs approval" : "off", "(raw status \(SMAppService.mainApp.status.rawValue))")
} else if arguments.contains("--duck-test") {
    // Lowers the output volume by 10% for half a second and checks it comes back exactly.
    Task { @MainActor in
        let ducker = AudioDucker()
        let before = AudioDucker.currentVolume()
        ducker.duck(to: 0.9)
        try? await Task.sleep(for: .milliseconds(500))
        let during = AudioDucker.currentVolume()
        let saved = UserDefaults.standard.dictionary(forKey: "duckRestore") != nil
        ducker.restore()
        try? await Task.sleep(for: .milliseconds(100))
        let after = AudioDucker.currentVolume()
        print("before \(before.map { String(format: "%.3f", $0) } ?? "n/a") · during \(during.map { String(format: "%.3f", $0) } ?? "n/a") · crash record \(saved) · after \(after.map { String(format: "%.3f", $0) } ?? "n/a") · restored \(before == after)")
        exit(0)
    }
    dispatchMain()
} else if arguments.contains("--resolve") {
    // `Driftflow --resolve`: prints which Apple model each language/accent choice resolves to.
    Task { @MainActor in
        guard #available(macOS 26.0, *) else {
            print("Apple's speech models need macOS 26; this Mac uses Parakeet only.")
            exit(0)
        }
        for (language, accent) in [("en", ""), ("en", "GB"), ("en", "IN"), ("en", "MY"), ("ms", ""), ("de", ""),
                                   ("fr", ""), ("es", ""), ("pt", ""), ("zh", ""), ("ja", ""), ("sw", "")] {
            let config = SpeechConfig(language: language, accent: accent, model: .automatic, vocabulary: [])
            let resolved = await SpeechEngine.resolve(config)
            print("\(language)\(accent.isEmpty ? "" : "/" + accent) → \(resolved.map { "\($0.0.identifier(.bcp47)) via \($0.1.displayName)" } ?? "unsupported → app falls back to English")")
        }
        exit(0)
    }
    dispatchMain()
} else if let index = arguments.firstIndex(of: "--batch"), index + 1 < arguments.count {
    // `Driftflow --batch <dir with manifest.json>`: the full app pipeline (Parakeet + Apple fallback +
    // number style + cleanup) over every clip; writes results_driftflow.json for scoring.
    let dir = URL(fileURLWithPath: arguments[index + 1])
    Task { @MainActor in exit(await transcribeBatch(dir)) }
    dispatchMain()
} else if let unknown = arguments.dropFirst().first(where: { $0.hasPrefix("--") && !guiOptions.contains($0) }) {
    // A test option this build doesn't know (e.g. a stale binary): never fall through to a second
    // full copy of the app, which would answer the dictation key alongside the real one.
    FileHandle.standardError.write(Data("Unknown option \(unknown)\n".utf8))
    exit(2)
} else {
    DriftflowApp.main()
}

/// `--legacy` (or macOS 15): the app's path without Apple's speech model. Parakeet only, with
/// pauses found by `PauseTracker`.
@MainActor
func useAppleSpeech() -> Bool {
    guard #available(macOS 26.0, *), !SpeechEngine.disabledForTesting else { return false }
    return !CommandLine.arguments.contains("--legacy")
}

@MainActor private var cliAppleEngine: AnyObject?

@MainActor
func beginSession(_ config: SpeechConfig, onUpdate: @escaping @MainActor (String, String) -> Void) async throws -> SpeechSession {
    if useAppleSpeech(), #available(macOS 26.0, *) {
        let engine = cliAppleEngine as? SpeechEngine ?? SpeechEngine()
        cliAppleEngine = engine
        return try await engine.begin(config, onUpdate: onUpdate)
    }
    return RecordingSession(language: config.language)
}

@MainActor
func prewarmSession(_ config: SpeechConfig) {
    if #available(macOS 26.0, *) { (cliAppleEngine as? SpeechEngine)?.prewarm(config) }
}

@MainActor
func transcribeBatch(_ dir: URL) async -> Int32 {
    struct Clip: Decodable { let file: String; let text: String }
    let parakeet = ParakeetEngine()
    let processor = TextProcessor()
    let config = SpeechConfig(language: "en", accent: "US", model: .automatic, vocabulary: [])
    let clock = ContinuousClock()
    do {
        if let index = CommandLine.arguments.firstIndex(of: "--vocab"), index + 1 < CommandLine.arguments.count {
            await parakeet.setVocabulary(CommandLine.arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        }
        try await parakeet.load(CommandLine.arguments.contains("--v2") ? .parakeetV2 : .parakeetUnified) { _ in }
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        var results: [[String: Any]] = []
        for clip in clips {
            let file = try AVAudioFile(forReading: dir.appendingPathComponent(clip.file))
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            let session = try await beginSession(config) { _, _ in }
            let finalizer = SegmentedFinalizer(parakeet: parakeet, recorder: session.recorder)
            session.onPhraseEnd = { finalizer.phraseEnded(at: $0) }
            let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
            while file.framePosition < file.length {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { break }
                try file.read(into: buffer, frameCount: chunk)
                guard buffer.frameLength > 0 else { break }
                session.feed(buffer)
            }
            if session is RecordingSession {
                // The clip arrived at once, so find its pauses in one pass (live, PauseDetector polls).
                let env = ProcessInfo.processInfo.environment
                var tracker = PauseTracker(pauseMilliseconds: env["PAUSE_MS"].flatMap(Int.init) ?? 400,
                                           margin: env["PAUSE_MARGIN"].flatMap(Float.init) ?? 9)
                for cut in tracker.consume(session.recorder.take()) { finalizer.phraseEnded(at: Double(cut) / 16_000) }
            }
            let start = clock.now
            let appleTask = Task { try await session.finish() }
            let parakeetText = await finalizer.finish()
            let elapsed = clock.now - start
            let appleText = try await appleTask.value
            let text = processor.process(parakeetText ?? appleText, english: true)
            let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            results.append(["file": clip.file, "ref": clip.text, "hyp": text, "ms": ms, "sec": seconds])
            prewarmSession(config)
        }
        try JSONSerialization.data(withJSONObject: results).write(to: dir.appendingPathComponent("results_driftflow.json"))
        print("wrote \(results.count) results")
        return 0
    } catch {
        FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

@MainActor
func transcribeFile(path: String, localeID: String, model: ModelPreference) async -> Int32 {
    let parts = (localeID.isEmpty ? "en-US" : localeID).split(separator: "-").map(String.init)
    let config = SpeechConfig(language: parts[0], accent: parts.count > 1 ? parts[1] : "", model: model, vocabulary: [])
    let clock = ContinuousClock()
    let parakeet = ParakeetEngine()
    let useParakeet = !CommandLine.arguments.contains("--apple-only")
    do {
        if useParakeet {
            if let index = CommandLine.arguments.firstIndex(of: "--vocab"), index + 1 < CommandLine.arguments.count {
                await parakeet.setVocabulary(CommandLine.arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            }
            try await parakeet.load(CommandLine.arguments.contains("--v2") ? .parakeetV2 : .parakeetUnified) { _ in }
        }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let seconds = Double(file.length) / file.processingFormat.sampleRate

        let realtime = CommandLine.arguments.contains("--realtime")
        var firstPartial: ContinuousClock.Instant?
        let loadStart = clock.now
        var appleFirst: ContinuousClock.Instant?
        let continuous = CommandLine.arguments.contains("model") || !useAppleSpeech()
        let session = try await beginSession(config) { _, _ in
            if appleFirst == nil { appleFirst = clock.now }
            if firstPartial == nil, !continuous { firstPartial = clock.now }
        }
        let finalizer = useParakeet ? SegmentedFinalizer(parakeet: parakeet, recorder: session.recorder) : nil
        if let finalizer { session.onPhraseEnd = { finalizer.phraseEnded(at: $0) } }
        let pauses = PauseDetector()
        var pauseCount = 0
        if session is RecordingSession {
            pauses.start(recorder: session.recorder) { pauseCount += 1; session.onPhraseEnd?($0) }
        }
        var runStart = clock.now
        // --preview model: the selected model drives the whole live preview (default: Apple, with an early Parakeet start).
        let early = ParakeetPreview()
        var earlyText: String?
        var previewUpdates = 0
        var lastPreview = ""
        if useParakeet {
            early.start(mode: continuous ? .continuous : .early, parakeet: parakeet, recorder: session.recorder,
                        finalizer: continuous ? finalizer : nil, appleHasText: { appleFirst != nil }) { settled, live in
                if firstPartial == nil { firstPartial = clock.now; earlyText = live }
                previewUpdates += 1
                lastPreview = SegmentedFinalizer.join([settled, live])
                // --preview-log: every update, to see how the live text changes over a long dictation.
                if CommandLine.arguments.contains("--preview-log") {
                    let at = String(format: "%6.1f", Double((clock.now - runStart).components.attoseconds) / 1e18 + Double((clock.now - runStart).components.seconds))
                    FileHandle.standardError.write(Data("[preview \(at)s] settled \(settled.split(separator: " ").count)w | \(lastPreview)\n".utf8))
                }
            }
        }
        let loadTime = clock.now - loadStart

        // --realtime paces the audio like a live microphone (100 ms buffers) so the numbers reflect
        // what a user feels: time to first live text, and delay between releasing the key and final text.
        runStart = clock.now
        let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { break }
            try file.read(into: buffer, frameCount: chunk)
            guard buffer.frameLength > 0 else { break }
            session.feed(buffer)
            if realtime { try await Task.sleep(for: .milliseconds(100)) }
        }
        early.stop()
        pauses.stop()
        if session is RecordingSession, !realtime, let finalizer {
            var tracker = PauseTracker()
            for cut in tracker.consume(session.recorder.take()) { pauseCount += 1; finalizer.phraseEnded(at: Double(cut) / 16_000) }
        }
        let releaseAt = clock.now
        // Same path as the app: Parakeet over the utterance, Apple's stream finalizing in parallel.
        let appleTask = Task { try await session.finish() }
        let parakeetText = await finalizer?.finish()
        let parakeetAt = clock.now
        let appleText = try await appleTask.value
        let text = parakeetText ?? appleText
        let runTime = clock.now - runStart
        if let parakeetText {
            FileHandle.standardError.write(Data("[parakeet] release → final text \(parakeetAt - releaseAt)\n[apple]    \(appleText)\n".utf8))
        }
        if realtime {
            let partial = firstPartial.map { "\($0 - runStart)" } ?? "none"
            let source = earlyText.map { "Parakeet early preview: \"\($0)\"" } ?? "Apple stream"
            let apple = appleFirst.map { "\($0 - runStart)" } ?? "none"
            FileHandle.standardError.write(Data("[realtime] first live text after \(partial) (\(source)); Apple's first text after \(apple) · release → final text \(clock.now - releaseAt)\n".utf8))
            if continuous {
                FileHandle.standardError.write(Data("[model preview] \(previewUpdates) updates · last preview before release: \"\(lastPreview)\"\n".utf8))
            }
        }

        print(text)
        fflush(stdout)
        let runSeconds = Double(runTime.components.seconds) + Double(runTime.components.attoseconds) / 1e18
        let summary = String(
            format: "\n[%@ · %@] audio %.1fs · model ready in %@ · transcribed in %.2fs (%.0f× real time)\n",
            session.languageCode ?? "?", session is RecordingSession ? "Parakeet only (macOS 15 path), \(pauseCount) pauses" : useParakeet ? "Parakeet final + Apple live" : "Apple only",
            seconds, "\(loadTime)", runSeconds, seconds / max(runSeconds, 0.001)
        )
        FileHandle.standardError.write(Data(summary.utf8))
        return 0
    } catch {
        FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
        return 1
    }
}
