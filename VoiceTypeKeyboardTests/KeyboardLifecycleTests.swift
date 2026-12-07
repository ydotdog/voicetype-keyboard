import Testing
import UIKit

// This bundle compiles the production controller and shared stores directly.
// It exercises UIKit lifecycle and actual controls, without substituting a
// separate state-machine implementation for the code that crashed on device.
@Suite(.serialized)
@MainActor
struct KeyboardLifecycleTests {
    @Test func embeddedKeyboardDeclaresItsActualCapabilities() throws {
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        let keyboard = try #require(Bundle(url: plugins.appendingPathComponent("VoiceTypeKeyboard.appex")))
        let extensionInfo = try #require(keyboard.infoDictionary?["NSExtension"] as? [String: Any])
        let attributes = try #require(extensionInfo["NSExtensionAttributes"] as? [String: Any])
        #expect(extensionInfo["NSExtensionPointIdentifier"] as? String == "com.apple.keyboard-service")
        #expect(extensionInfo["NSExtensionPrincipalClass"] as? String == "VoiceTypeKeyboard.KeyboardViewController")
        #expect(attributes["IsASCIICapable"] as? Bool == false)
        #expect(attributes["RequestsOpenAccess"] as? Bool == true)
    }

    @Test func actualControllerLoadsWithoutAHostDocument() {
        withCleanStores {
            let controller = KeyboardViewController()
            controller.loadViewIfNeeded()
            #expect(controller.isViewLoaded)
            #expect(controller.view.window == nil)
        }
    }

    @Test func keyboardLayoutKeepsTextControlsUsableAtCompactAndWideWidths() async throws {
        try await withCleanStores {
            // Still images must capture the final measured state, not the first
            // frame of a UIKit transition whose bars are entering the hierarchy.
            let animationsWereEnabled = UIView.areAnimationsEnabled
            UIView.setAnimationsEnabled(false)
            defer { UIView.setAnimationsEnabled(animationsWereEnabled) }
            let pasteboard = try privatePasteboard()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            pasteboard.string = "Copied text"
            // STORE_ASSETS is set by scripts/render_store_screenshots.sh, which
            // builds the App Store screenshots from these images.
            let directory = ProcessInfo.processInfo.environment["STORE_ASSETS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("VoiceTypeUIReview", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // 466, 669 and 951 pt approximate iPhone Duo: closed, open in
            // portrait and open in landscape.
            for width in [320, 390, 466, 669, 768, 951] {
                for (styleName, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
                    var transcribingHeight: CGFloat = 0
                    for stateName in ["off", "ready", "recording", "transcribing", "streaming", "access"] {
                        let controller = FixtureKeyboardController()
                        let fixture = controller.fixture
                        controller.fullAccess = stateName != "access"
                        if stateName == "off" { fixture.credential = nil }
                        fixture.holdsResponse = true
                        fixture.partials = stateName == "streaming" ? ["Let's"] : []
                        defer { fixture.holdsResponse = false }
                        controller.pasteboard = pasteboard
                        controller.proxy.testDocumentIdentifier = UUID()
                        controller.proxy.testKeyboardAppearance = style == .dark ? .dark : .light
                        try await withVisibleController(controller) {
                            if stateName == "access" {
                                try control("keyboard.primaryAction", in: controller).sendActions(for: .touchUpInside)
                            }
                            if ["recording", "transcribing", "streaming"].contains(stateName) {
                                try startClip(controller)
                                // Synthetic speech for visual QA; production
                                // measures the microphone.
                                for _ in 0..<10 { hear(controller) }
                            }
                            if ["transcribing", "streaming"].contains(stateName) {
                                tap(try control("keyboard.primaryAction", in: controller))
                            }
                            if stateName == "streaming" {
                                // Heard text is typed into the field. It shows
                                // above the keys only once the user has edited
                                // what was typed.
                                try await waitUntil { controller.proxy.documentText == "Let's" }
                                controller.proxy.documentText = "Let's not"
                                fixture.sendPartial?("Let's move the design review to Thursday afternoon so everyone can join")
                            }
                            let fittingSize = controller.view.systemLayoutSizeFitting(
                                CGSize(width: CGFloat(width), height: 0),
                                withHorizontalFittingPriority: .required,
                                verticalFittingPriority: .fittingSizeLevel)
                            controller.view.window?.frame.size = fittingSize
                            controller.view.superview?.frame.size = fittingSize
                            controller.view.frame = CGRect(origin: .zero, size: fittingSize)
                            controller.view.setNeedsLayout()
                            controller.view.layoutIfNeeded()
                            if stateName == "recording" {
                                let wave = try #require(descendant("keyboard.audioWaveform", in: controller.view) as? KeyboardAudioWaveformView)
                                let heights = wave.renderedBarHeights
                                #expect(heights.count == KeyboardAudioWaveformView.barCount)
                                #expect(heights.allSatisfy { $0 > KeyboardAudioWaveformView.minimumBarHeight })
                                #expect(heights[KeyboardAudioWaveformView.barCount / 2] > heights[0])
                                let waveFrame = wave.convert(wave.bounds, to: controller.view)
                                let waveAction = try control("keyboard.primaryAction", in: controller)
                                #expect(waveAction.convert(waveAction.bounds, to: controller.view).contains(waveFrame))
                            }
                            // Without Full Access the clipboard is out of
                            // reach, so the Paste key stays out of the row.
                            let showsPaste = stateName != "access"
                            #expect(try control("keyboard.paste", in: controller).isHidden == !showsPaste)
                            for identifier in (showsPaste ? ["keyboard.paste"] : []) + ["keyboard.return", "keyboard.delete"] {
                                let key = try control(identifier, in: controller)
                                #expect(key.bounds.width >= 44 && key.bounds.height >= 44)
                                let frame = key.convert(key.bounds, to: controller.view)
                                #expect(controller.view.bounds.contains(frame))
                            }
                            let action = try control("keyboard.primaryAction", in: controller)
                            let bottomKey = try control("keyboard.return", in: controller)
                            let actionFrame = action.convert(action.bounds, to: controller.view)
                            let bottomFrame = bottomKey.convert(bottomKey.bounds, to: controller.view)
                            #expect(actionFrame.maxY < bottomFrame.minY)
                            // Compact keyboards keep the phone-sized controls;
                            // wider ones let them grow with the row, up to a cap.
                            let expectedActionWidth = min(max(CGFloat(width) * 0.45, 224), 400)
                            #expect(abs(actionFrame.width - expectedActionWidth) <= 1)
                            #expect(abs(actionFrame.midX - controller.view.bounds.midX) <= 1)
                            if width >= 390 {
                                let expectedReturnWidth = min(max(CGFloat(width) * 0.28, 160), 320)
                                #expect(abs(bottomFrame.width - expectedReturnWidth) <= 1)
                            }
                            let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view))
                            #expect(preview.isHidden == (stateName != "streaming"))
                            if stateName == "transcribing" { transcribingHeight = fittingSize.height }
                            if stateName == "streaming" {
                                // Heard text shares the brand row, so the keyboard keeps its height.
                                #expect(fittingSize.height == transcribingHeight)
                                let previewFrame = preview.convert(preview.bounds, to: controller.view)
                                #expect(previewFrame.width >= 60)
                                #expect(controller.view.bounds.contains(previewFrame))
                                #expect(previewFrame.maxY <= actionFrame.minY)
                            }
                            if stateName == "access" {
                                let helper = try #require(descendant("keyboard.helper", in: controller.view))
                                let helperFrame = helper.convert(helper.bounds, to: controller.view)
                                #expect(actionFrame.maxY < helperFrame.minY)
                                #expect(helperFrame.maxY < bottomFrame.minY)
                            }
                            let renderer = UIGraphicsImageRenderer(bounds: controller.view.bounds)
                            let rendered = renderer.image { context in
                                // The native keyboard material is transparent in
                                // a test host. Render on a neutral host surface;
                                // the physical host's blur remains a device check.
                                UIColor.secondarySystemBackground.resolvedColor(with: controller.traitCollection).setFill()
                                context.fill(controller.view.bounds)
                                controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
                            }
                            let data = try #require(rendered.pngData())
                            try data.write(to: directory.appendingPathComponent("keyboard-\(stateName)-\(styleName)-\(width).png"))
                        }
                    }
                }
            }
        }
    }

    @Test func teardownWithoutDisappearanceInvalidatesTheRunLoopTimer() async throws {
        try await withCleanStores {
            weak var releasedController: FixtureKeyboardController?
            let timer = try autoreleasepool {
                let controller = FixtureKeyboardController()
                releasedController = controller
                controller.loadViewIfNeeded()
                setVisible(true, controller: controller)
                return try #require(controller.refreshTimer)
            }
            defer { timer.invalidate() }
            // UIKit and an already-queued timer task may retain a controller
            // until the current run-loop turn finishes. Do not confuse that
            // bounded teardown work with a surviving run-loop timer.
            for _ in 0..<50 {
                if releasedController == nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(releasedController == nil)
            #expect(!timer.isValid)
        }
    }

    @Test func teardownDuringLiveRecordingInvalidatesDisplayLinkAndTimer() async throws {
        try await withCleanStores {
            weak var releasedController: FixtureKeyboardController?
            weak var releasedDisplayLink: CADisplayLink?
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 160))
            let host = KeyboardTestHostController()
            window.rootViewController = host
            window.isHidden = false
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let timer: Timer = try autoreleasepool {
                let controller = FixtureKeyboardController()
                controller.isReduceMotionEnabledOverride = false
                controller.proxy.testDocumentIdentifier = UUID()
                releasedController = controller
                host.addChild(controller)
                controller.loadViewIfNeeded()
                host.view.addSubview(controller.view)
                controller.view.frame = host.view.bounds
                controller.didMove(toParent: host)
                setVisible(true, controller: controller)
                try startClip(controller)
                hear(controller)
                let link = try #require(controller.waveformDisplayLink)
                releasedDisplayLink = link
                let activeTimer = try #require(controller.refreshTimer)
                // Tear down without viewWillDisappear to mirror sudden extension kill.
                controller.willMove(toParent: nil)
                controller.view.removeFromSuperview()
                controller.removeFromParent()
                controller.fixture.cleanUp()
                return activeTimer
            }
            defer { timer.invalidate() }
            for _ in 0..<50 {
                if releasedController == nil && releasedDisplayLink == nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(releasedController == nil)
            #expect(releasedDisplayLink == nil)
            #expect(!timer.isValid)
        }
    }

    @Test func waveformRespondsToMeasuredSoundAndSilenceWithoutReplayingSamples() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.isReduceMotionEnabledOverride = false
            controller.proxy.testDocumentIdentifier = UUID()
            // Keeps the clip in "Transcribing" once it is stopped.
            controller.fixture.holdsResponse = true
            defer { controller.fixture.holdsResponse = false }
            try withVisibleController(controller) {
                #expect(controller.refreshTimer?.timeInterval == 0.25)
                #expect(controller.waveformDisplayLink == nil)
                let action = try control("keyboard.primaryAction", in: controller)
                let minHeight = KeyboardAudioWaveformView.minimumBarHeight
                let centerIndex = KeyboardAudioWaveformView.barCount / 2

                try startClip(controller)
                hear(controller, amplitude: 0.008)
                controller.view.layoutIfNeeded()
                let wave = try #require(descendant("keyboard.audioWaveform", in: controller.view) as? KeyboardAudioWaveformView)
                let quiet = wave.renderedBarHeights
                #expect(quiet.count == KeyboardAudioWaveformView.barCount)
                #expect(quiet[centerIndex] > minHeight)
                #expect(controller.waveformDisplayLink != nil)
                #expect(controller.refreshTimer?.timeInterval == 0.25)

                // Re-running state refreshes with the same sample must not replay it.
                for _ in 0..<3 { controller.textDidChange(nil) }
                #expect(wave.renderedBarHeights == quiet)

                // Louder speech rises rapidly across the sculpted bell.
                hear(controller, seconds: 0.2)
                for _ in 0..<3 { controller.advanceWaveformFrame(dt: 1.0 / 60.0) }
                let loud = wave.renderedBarHeights
                #expect(loud[centerIndex] > quiet[centerIndex])
                #expect(loud[centerIndex] > loud[0])
                #expect(abs(loud[0] - loud[KeyboardAudioWaveformView.barCount - 1]) < 0.01)
                #expect(action.accessibilityLabel == "Tap to finish recording")
                #expect(action === (try control("keyboard.primaryAction", in: controller)))

                // Silence glides smoothly down and settles cleanly to motionless resting dots.
                // The refresh reads the level: frames read it at most every 8 ms.
                hear(controller, seconds: 0.02, amplitude: 0)
                controller.advanceWaveformFrame(dt: 1.0 / 60.0)
                let midRelease = wave.renderedBarHeights[centerIndex]
                #expect(midRelease < loud[centerIndex] && midRelease > minHeight)
                for _ in 1...55 {
                    hear(controller, seconds: 0.02, amplitude: 0)
                    controller.advanceWaveformFrame(dt: 1.0 / 60.0)
                }
                let settled = wave.renderedBarHeights
                #expect(settled.allSatisfy { abs($0 - minHeight) <= 0.01 })
                // Further silent frames never invent idle motion.
                for _ in 0..<10 { controller.advanceWaveformFrame(dt: 1.0 / 60.0) }
                #expect(wave.renderedBarHeights == settled)

                // Tapping the waveform pill stops recording and tears down the display link immediately.
                hear(controller, seconds: 0.2)
                controller.advanceWaveformFrame(dt: 1.0 / 60.0)
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)
                tap(action)
                #expect(controller.fixture.capture.stopCount == 1)
                #expect(action.accessibilityLabel == "Transcribing")
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer?.timeInterval == 0.25)
            }
        }
    }

    @Test func waveformClearsWhenSamplesStallAccessIsRevokedOrKeyboardLeaves() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.isReduceMotionEnabledOverride = false
            controller.proxy.testDocumentIdentifier = UUID()
            let minHeight = KeyboardAudioWaveformView.minimumBarHeight
            let centerIndex = KeyboardAudioWaveformView.barCount / 2
            try withVisibleController(controller) {
                try startClip(controller)
                hear(controller)
                controller.view.layoutIfNeeded()
                let wave = try #require(descendant("keyboard.audioWaveform", in: controller.view) as? KeyboardAudioWaveformView)
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)
                #expect(controller.waveformDisplayLink != nil)

                // A microphone that stops delivering sound resets the bars.
                Thread.sleep(forTimeInterval: RecordingAudioLevelStore.freshnessWindow.upperBound + 0.1)
                controller.textDidChange(nil)
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })

                // Fresh sample resumes.
                hear(controller)
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)

                // Revoking Full Access resets immediately and stops the display link.
                controller.fullAccess = false
                controller.textDidChange(nil)
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer?.timeInterval == 0.25)

                // Restoring Full Access resumes live waveform.
                controller.fullAccess = true
                hear(controller)
                controller.view.layoutIfNeeded()
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)
                #expect(controller.waveformDisplayLink != nil)

                // Leaving the screen resets bars and stops both timer and display link.
                setVisible(false, controller: controller)
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer == nil)
            }
        }
    }

    @Test func waveformRespectsReduceMotionWithoutRunningDisplayLink() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.isReduceMotionEnabledOverride = true
            controller.proxy.testDocumentIdentifier = UUID()
            let minHeight = KeyboardAudioWaveformView.minimumBarHeight
            let centerIndex = KeyboardAudioWaveformView.barCount / 2
            try withVisibleController(controller) {
                try startClip(controller)
                hear(controller)
                let wave = try #require(descendant("keyboard.audioWaveform", in: controller.view) as? KeyboardAudioWaveformView)
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer?.timeInterval == 0.12)
                let active = wave.renderedBarHeights
                #expect(active[centerIndex] > active[0])
                #expect(active[0] > minHeight)

                hear(controller, amplitude: 0)
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })
            }
        }
    }

    @Test func nullableObjectiveCIdentityCrossesSwiftBoundarySafely() {
        let controller = FixtureKeyboardController()
        #expect(VTKeyboardDocumentIdentifier(controller) == nil)
        let identifier = UUID()
        controller.proxy.testDocumentIdentifier = identifier
        #expect(VTKeyboardDocumentIdentifier(controller) as UUID? == identifier)
        controller.proxy.testDocumentIdentifier = nil
        #expect(VTKeyboardDocumentIdentifier(controller) == nil)
    }

    @Test func nilIdentityDuringLoadAppearanceAndTextChangesCannotInsertOrRecord() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.loadViewIfNeeded()
            #expect(controller.isViewLoaded)
            try withVisibleController(controller) {
                controller.textDidChange(nil)
                let action = try control("keyboard.primaryAction", in: controller)
                #expect(!action.isEnabled)
                tap(action)
                try control("keyboard.return", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.delete", in: controller).sendActions(for: .touchUpInside)
                #expect(controller.fixture.capture.startCount == 0)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(controller.proxy.deleteCount == 0)
            }
        }
    }

    @Test func aTranscriptFinishedInTheAppIsNeverTypedByTheKeyboard() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                // A clip retried from History belongs in History, not in
                // whatever field the keyboard is typing into now.
                let retried = TranscriptSnapshot(id: UUID().uuidString, text: "Older recovered clip", createdAt: Date(), chargeText: nil)
                SharedTranscriptStore.appendHistory(retried)
                SharedTranscriptStore.latest = retried
                controller.textDidChange(nil)
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func anAppearanceCallbackWithoutAWindowCannotStartRecording() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            controller.loadViewIfNeeded()
            setVisible(true, controller: controller)
            defer { setVisible(false, controller: controller) }
            let action = try control("keyboard.primaryAction", in: controller)
            #expect(controller.view.window == nil)
            #expect(!action.isEnabled)
            tap(action)
            #expect(controller.fixture.capture.startCount == 0)
        }
    }

    @Test func revokingFullAccessBeforeTheResultKeepsTheTextOutOfTheField() async throws {
        try await withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(controller) {
                try recordAndStopClip(controller)
                controller.fullAccess = false
                try await finishTranscribing(controller)
                #expect(controller.proxy.insertedTexts.isEmpty)
                controller.fullAccess = true
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func missingIdentityAfterStopKeepsTheTextOutEvenWhenTheSameFieldReturns() async throws {
        try await withCleanStores {
            let controller = FixtureKeyboardController()
            let identifier = UUID()
            controller.proxy.testDocumentIdentifier = identifier
            try await withVisibleController(controller) {
                try recordAndStopClip(controller)
                controller.proxy.testDocumentIdentifier = nil
                controller.textDidChange(nil)
                controller.proxy.testDocumentIdentifier = identifier
                try await finishTranscribing(controller)
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func disappearingBeforeTheResultPreventsInsertionAndKeyActions() async throws {
        try await withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(controller) {
                try recordAndStopClip(controller)
                setVisible(false, controller: controller)
                try await finishTranscribing(controller)
                controller.textDidChange(nil)
                try control("keyboard.return", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.delete", in: controller).sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(controller.proxy.deleteCount == 0)
                setVisible(true, controller: controller)
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    /// App Review 4.4.1: the keyboard must be useful with Full Access off.
    @Test func withoutFullAccessTheKeyboardTypes() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fullAccess = false
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let typing = try #require(descendant("keyboard.typing", in: controller.view))
                #expect(!typing.isHidden)
                #expect(try control("keyboard.primaryAction", in: controller).isHidden)

                // A new field starts a sentence, so the first letter is a capital.
                try control("keyboard.key.h", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.key.i", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.space", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.numbers", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.key.2", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.symbols", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.key.#", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.letters", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.shift", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.key.a", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.key.a", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.typing.return", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.typing.delete", in: controller).sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts == ["H", "i", " ", "2", "#", "A", "a", "\n"])
                #expect(controller.proxy.deleteCount == 1)

                // The banner says how to turn dictation on, and never records.
                let banner = try control("keyboard.fullAccessBanner", in: controller)
                #expect(banner.accessibilityLabel == "Allow Full Access to dictate")
                banner.sendActions(for: .touchUpInside)
                #expect(banner.accessibilityLabel?.contains("Settings → Apps → VoiceType") == true)
                #expect(controller.fixture.capture.startCount == 0)

                // With Full Access the dictation keyboard comes back.
                controller.fullAccess = true
                controller.textDidChange(nil)
                #expect(typing.isHidden)
                #expect(!(try control("keyboard.primaryAction", in: controller).isHidden))
            }
        }
    }

    @Test func withoutFullAccessNothingIsTypedWithoutAFocusedField() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fullAccess = false
            controller.proxy.testDocumentIdentifier = nil
            try withVisibleController(controller) {
                try control("keyboard.key.q", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.typing.delete", in: controller).sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(controller.proxy.deleteCount == 0)
            }
        }
    }

    @Test func sentenceStartsAreCapitalized() {
        #expect(KeyboardTypingView.startsSentence(after: nil))
        #expect(KeyboardTypingView.startsSentence(after: ""))
        #expect(KeyboardTypingView.startsSentence(after: "Done. "))
        #expect(KeyboardTypingView.startsSentence(after: "Line\n"))
        #expect(!KeyboardTypingView.startsSentence(after: "Done."))
        #expect(!KeyboardTypingView.startsSentence(after: "one "))
        #expect(!KeyboardTypingView.startsSentence(after: "on"))
    }

    @Test func aLongLivePartialKeepsTheStartAlreadyTyped() {
        let typed = "The start of a long dictation that the service no longer repeats, then the part it still sends"
        // Whole partials are typed as they are.
        #expect(KeyboardViewController.liveDraft(partial: "Hello", typed: "Hell") == "Hello")
        // Only the end arrives: it is joined onto what is typed, revisions included.
        #expect(KeyboardViewController.liveDraft(partial: "…then the part it still sends, and more", typed: typed)
                == typed + ", and more")
        // An end that cannot be lined up leaves the typed text alone.
        #expect(KeyboardViewController.liveDraft(partial: "…something else entirely", typed: typed) == typed)
    }

    @Test func microphoneOffOffersAnUnobstructedSystemAppLink() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            // Signed out: only the app can fix that.
            controller.fixture.credential = nil
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let action = try control("keyboard.primaryAction", in: controller)
                #expect(action.isHidden)
                #expect(!action.isEnabled)
                let link = try #require(descendant("keyboard.openApp", in: controller.view))
                #expect(!link.isHidden)
                controller.view.layoutIfNeeded()
                let point = link.convert(CGPoint(x: link.bounds.midX, y: link.bounds.midY), to: controller.view)
                let hit = try #require(controller.view.hitTest(point, with: nil))
                #expect(hit === link || hit.isDescendant(of: link))
                #expect(!hit.isDescendant(of: action))
                tap(action)
                let notice = try #require(descendant("keyboard.helper", in: controller.view))
                #expect(notice.isHidden)
                #expect(controller.fixture.capture.startCount == 0)
                controller.fixture.credential = KeyboardCredential(token: "token", userID: "user-1")
                controller.textDidChange(nil)
                #expect(link.isHidden)
                #expect(!action.isHidden && action.isEnabled)
            }
        }
    }

    @Test func theLinkToTheAppNeedsFullAccess() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fixture.credential = nil
            controller.fullAccess = false
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let link = try #require(descendant("keyboard.openApp", in: controller.view))
                #expect(link.isHidden)
                controller.fullAccess = true
                controller.textDidChange(nil)
                #expect(!link.isHidden)
                controller.fullAccess = false
                controller.textDidChange(nil)
                #expect(link.isHidden)
            }
        }
    }

    @Test func keyboardReplacesTheSystemDictationKey() {
        withCleanStores {
            let controller = KeyboardViewController()
            controller.loadViewIfNeeded()
            #expect(controller.hasDictationKey)
        }
    }

    @Test func pasteKeyInsertsClipboardTextIntoTheActiveField() throws {
        try withCleanStores { try withPrivatePasteboard { pasteboard in
            let controller = FixtureKeyboardController()
            controller.pasteboard = pasteboard
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let paste = try control("keyboard.paste", in: controller)
                let returnKey = try control("keyboard.return", in: controller)
                // Nothing to paste: the key stays out of the row, and the
                // remaining keys stay centered.
                #expect(paste.isHidden)
                controller.view.layoutIfNeeded()
                let rowWithoutPaste = try #require(returnKey.superview).frame
                #expect(abs(rowWithoutPaste.midX - controller.view.bounds.midX) <= 1)

                pasteboard.string = "Copied from another app"
                controller.textDidChange(nil)
                #expect(!paste.isHidden && paste.isEnabled)
                controller.view.layoutIfNeeded()
                #expect(paste.bounds.width >= 44 && paste.bounds.height >= 44)
                #expect(try #require(returnKey.superview).frame.width > rowWithoutPaste.width)
                paste.sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts == ["Copied from another app"])

                // Emptied since the last refresh: the tap explains instead of
                // inserting, and the key leaves.
                pasteboard.items = []
                paste.sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts == ["Copied from another app"])
                let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)
                #expect(helper.text == "The clipboard has no text to paste.")
                #expect(paste.isHidden)
            }
        } }
    }

    @Test func pasteKeyNeedsFullAccessAndAFocusedField() throws {
        try withCleanStores { try withPrivatePasteboard { pasteboard in
            pasteboard.string = "Private clipboard"
            let controller = FixtureKeyboardController()
            controller.pasteboard = pasteboard
            controller.fullAccess = false
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let paste = try control("keyboard.paste", in: controller)
                #expect(paste.isHidden)
                paste.sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts.isEmpty)
                controller.fullAccess = true
                controller.proxy.testDocumentIdentifier = nil
                controller.textDidChange(nil)
                #expect(!paste.isHidden)
                #expect(!paste.isEnabled)
                paste.sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        } }
    }

    @Test func compactKeyboardWithOwnGlobeKeepsEveryTextKeyReachable() throws {
        try withCleanStores {
            let pasteboard = try privatePasteboard()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            pasteboard.string = "Copied text"
            let controller = FixtureKeyboardController()
            controller.showGlobe = true
            controller.pasteboard = pasteboard
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                controller.view.frame.size.width = 320
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                for identifier in ["keyboard.nextKeyboard", "keyboard.paste", "keyboard.return", "keyboard.delete", "keyboard.primaryAction"] {
                    let key = try control(identifier, in: controller)
                    #expect(!key.isHidden)
                    #expect(key.bounds.width >= 44 && key.bounds.height >= 44)
                    #expect(controller.view.bounds.contains(key.convert(key.bounds, to: controller.view)))
                }
            }
        }
    }

    @Test func aClipThatCouldNotBeTranscribedSaysWhatHappenedToIt() async throws {
        try await withCleanStores {
            let failed = FixtureKeyboardController()
            failed.fixture.result = .failure(BackendClientError.httpError(status: 503, message: "", context: .general))
            failed.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(failed) {
                let helper = try #require(descendant("keyboard.helper", in: failed.view) as? UILabel)
                try recordAndStopClip(failed)
                #expect(helper.isHidden)
                try await finishTranscribing(failed)
                #expect(helper.text == "Couldn't transcribe — saved in History")
                #expect(!helper.isHidden)
                failed.textDidChange(nil)
                failed.textDidChange(nil)
                #expect(helper.text == "Couldn't transcribe — saved in History")
                #expect(!helper.isHidden)
                #expect(failed.proxy.insertedTexts.isEmpty)
            }

            let silent = FixtureKeyboardController()
            silent.fixture.result = .failure(BackendClientError.httpError(status: 422, message: "", context: .general, code: "no_speech"))
            silent.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(silent) {
                let helper = try #require(descendant("keyboard.helper", in: silent.view) as? UILabel)
                try recordAndStopClip(silent)
                try await finishTranscribing(silent)
                #expect(helper.text == "No speech detected — audio still charged")
                #expect(!helper.isHidden)
            }
        }
    }

    @Test func stateChangesClearOnlyTheNoticesTheyOwn() async throws {
        try await withCleanStores {
            let pasteboard = try privatePasteboard()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            let controller = FixtureKeyboardController()
            controller.pasteboard = pasteboard
            controller.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(controller) {
                let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)
                let action = try control("keyboard.primaryAction", in: controller)
                try startClip(controller)
                pasteboard.items = []
                try control("keyboard.paste", in: controller).sendActions(for: .touchUpInside)
                #expect(helper.text == "The clipboard has no text to paste.")
                // Refreshes during recording and transcribing, and the return
                // to idle, all leave a timed notice to its own timer.
                controller.fixture.holdsResponse = true
                controller.fixture.partials = []
                hear(controller, seconds: 1)
                #expect(helper.text == "The clipboard has no text to paste.")
                // Tapping the mic dismisses the notice, so it is shown again.
                tap(action)
                #expect(action.accessibilityLabel == "Transcribing")
                #expect(helper.isHidden)
                try control("keyboard.paste", in: controller).sendActions(for: .touchUpInside)
                controller.textDidChange(nil)
                #expect(helper.text == "The clipboard has no text to paste.")
                try await finishTranscribing(controller)
                controller.textDidChange(nil)
                #expect(action.accessibilityLabel == "Tap to speak")
                #expect(helper.text == "The clipboard has no text to paste.")
                #expect(!helper.isHidden)

                // A status notice still clears once the state it explains changes.
                controller.fullAccess = false
                controller.textDidChange(nil)
                action.sendActions(for: .touchUpInside)
                #expect(helper.text == "Settings → Apps → VoiceType → Keyboards → Allow Full Access.")
                controller.fullAccess = true
                controller.textDidChange(nil)
                #expect(helper.isHidden)
            }
        }
    }

    @Test func stopWaitingReEnablesActionControlAfterWaitThreshold() async throws {
        try await withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fixture.stopWaitingAfter = 0.05
            controller.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(controller) {
                try recordAndStopClip(controller)
                let action = try control("keyboard.primaryAction", in: controller)
                #expect(!action.isEnabled)
                #expect(action.accessibilityLabel == "Transcribing")

                try await Task.sleep(for: .milliseconds(80))
                // Refresh without any other state changing: canStopWaiting alone must update UI.
                controller.textDidChange(nil)
                #expect(action.isEnabled)
                #expect(action.accessibilityLabel == "Transcribing. Tap to stop waiting")

                tap(action)
                #expect(action.accessibilityLabel == "Tap to speak")
                controller.fixture.holdsResponse = false
            }
        }
    }

    @Test func holdToTalkImmediateFailureDoesNotStartSecondClipOnFingerUp() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            controller.fixture.capture.startResult = .failed(unavailable: true, message: "mic busy")
            try withVisibleController(controller) {
                let action = try control("keyboard.primaryAction", in: controller)
                let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)

                action.sendActions(for: .touchDown)
                #expect(controller.fixture.capture.startCount == 1)
                #expect(helper.text == "Couldn't record here. Try again.")

                // Lifting the finger after an immediate failure must not start a new recording or clear the notice.
                action.sendActions(for: .touchUpInside)
                #expect(controller.fixture.capture.startCount == 1)
                #expect(helper.text == "Couldn't record here. Try again.")
            }
        }
    }

    @Test func clearingFieldAfterFirstPartialDetectsEditBeforeSecondPartial() async throws {
        try await withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fixture.holdsResponse = true
            controller.fixture.partials = ["Good morning"]
            controller.proxy.testDocumentIdentifier = UUID()
            try await withVisibleController(controller) {
                try startClip(controller)
                hear(controller, seconds: 1)
                let action = try control("keyboard.primaryAction", in: controller)
                tap(action)
                try await waitUntil { controller.proxy.documentText == "Good morning" }

                // User clears the field after only a single partial was typed.
                controller.proxy.documentText = ""
                controller.textDidChange(nil)
                controller.fixture.sendPartial?("Good morning everyone.")
                try await Task.sleep(for: .milliseconds(30))
                controller.textDidChange(nil)

                // Must detect the field was cleared instead of appending only " everyone.".
                #expect(controller.proxy.documentText == "")
                controller.fixture.holdsResponse = false
            }
        }
    }

    @Test func switchingTypingPagesDoesNotAccumulateGlobeButtonConstraints() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fullAccess = false
            controller.showGlobe = true
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let typing = try #require(descendant("keyboard.typing", in: controller.view) as? KeyboardTypingView)
                let initialCount = typing.nextKeyboardButton.constraints.count
                for _ in 0..<5 {
                    try control("keyboard.numbers", in: controller).sendActions(for: .touchUpInside)
                    try control("keyboard.letters", in: controller).sendActions(for: .touchUpInside)
                }
                #expect(typing.nextKeyboardButton.constraints.count == initialCount)
            }
        }
    }

    /// Reading `UIPasteboard.general` from a test shows the system paste
    /// prompt and stalls the run, so paste tests get a throwaway pasteboard.
    private func withPrivatePasteboard(body: (UIPasteboard) throws -> Void) throws {
        let pasteboard = try privatePasteboard()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        try body(pasteboard)
    }

    /// An empty clipboard of the test's own. The caller removes it.
    private func privatePasteboard() throws -> UIPasteboard {
        try #require(UIPasteboard(name: UIPasteboard.Name("voicetype-tests-\(UUID().uuidString)"), create: true))
    }

    private func descendant(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { descendant(identifier, in: $0) }.first
    }

    private func tap(_ control: UIControl) {
        control.sendActions(for: .touchDown)
        control.sendActions(for: .touchUpInside)
    }

    /// Taps the mic. The clip keeps recording until the next tap.
    private func startClip(_ controller: FixtureKeyboardController) throws {
        controller.holdToTalkThreshold = 60
        let action = try control("keyboard.primaryAction", in: controller)
        #expect(action.isEnabled)
        let starts = controller.fixture.capture.startCount
        tap(action)
        #expect(controller.fixture.capture.startCount == starts + 1)
    }

    /// Sound reaching the microphone, and the keyboard's next refresh.
    private func hear(_ controller: FixtureKeyboardController, seconds: Double = 0.05, amplitude: Double = 0.5) {
        controller.fixture.capture.speak(seconds: seconds, amplitude: amplitude)
        controller.textDidChange(nil)
    }

    /// Leaves the clip in "Transcribing" until `finishTranscribing`.
    private func recordAndStopClip(_ controller: FixtureKeyboardController) throws {
        controller.fixture.holdsResponse = true
        controller.fixture.partials = []
        try startClip(controller)
        hear(controller, seconds: 1)
        let action = try control("keyboard.primaryAction", in: controller)
        tap(action)
        #expect(controller.fixture.capture.stopCount == 1)
        #expect(action.accessibilityLabel == "Transcribing")
    }

    /// Lets the held request answer, and waits for the keyboard to act on it.
    private func finishTranscribing(_ controller: FixtureKeyboardController) async throws {
        let dictation = controller.fixture
        dictation.holdsResponse = false
        try await waitUntil { dictation.isSettled }
        // The keyboard handles the outcome in the same turn the request ends.
        await Task.yield()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "Timed out waiting for the keyboard")
    }

    private func control(_ identifier: String, in controller: UIViewController) throws -> UIControl {
        func find(_ view: UIView) -> UIControl? {
            if view.accessibilityIdentifier == identifier { return view as? UIControl }
            return view.subviews.lazy.compactMap(find).first
        }
        return try #require(find(controller.view), "Missing actual keyboard control: \(identifier)")
    }

    private func withVisibleController(_ controller: KeyboardViewController, body: () throws -> Void) rethrows {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 160))
        let host = KeyboardTestHostController()
        window.rootViewController = host
        window.isHidden = false
        host.addChild(controller)
        controller.loadViewIfNeeded()
        host.view.addSubview(controller.view)
        controller.view.frame = host.view.bounds
        controller.didMove(toParent: host)
        setVisible(true, controller: controller)
        #expect(controller.view.window != nil)
        defer {
            setVisible(false, controller: controller)
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
            (controller as? FixtureKeyboardController)?.fixture.cleanUp()
        }
        try body()
    }


    private func withVisibleController(_ controller: KeyboardViewController, body: () async throws -> Void) async rethrows {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 160))
        let host = KeyboardTestHostController()
        window.rootViewController = host
        window.isHidden = false
        host.addChild(controller)
        controller.loadViewIfNeeded()
        host.view.addSubview(controller.view)
        controller.view.frame = host.view.bounds
        controller.didMove(toParent: host)
        setVisible(true, controller: controller)
        #expect(controller.view.window != nil)
        defer {
            setVisible(false, controller: controller)
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
            (controller as? FixtureKeyboardController)?.fixture.cleanUp()
        }
        try await body()
    }

    private func setVisible(_ visible: Bool, controller: UIViewController) {
        controller.beginAppearanceTransition(visible, animated: false)
        controller.endAppearanceTransition()
    }

    private func withCleanStores(body: () throws -> Void) rethrows {
        let restore = clearStores()
        defer { restore() }
        try body()
    }

    private func withCleanStores(body: () async throws -> Void) async rethrows {
        let restore = clearStores()
        defer { restore() }
        try await body()
    }

    /// Empties the shared transcript stores. The result puts them back.
    private func clearStores() -> () -> Void {
        let keys = ["latestTranscript", "transcriptHistory"]
        let defaults = UserDefaults(suiteName: AppConstants.appGroup)!
        let previous = keys.map { defaults.object(forKey: $0) }
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.synchronize()
        return {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            defaults.synchronize()
        }
    }
}

@MainActor
private final class FixtureKeyboardController: KeyboardViewController {
    let proxy = KeyboardTestDocumentProxy()
    /// Signed in with the microphone allowed, and a test double for the
    /// microphone. Clear `credential` to see a keyboard that cannot record.
    let fixture = KeyboardLocalDictationTests.Fixture()
    var fullAccess = true
    var showGlobe = false
    override var textDocumentProxy: any UITextDocumentProxy { proxy }
    override var hasFullAccess: Bool { fullAccess }
    override var needsInputModeSwitchKey: Bool { showGlobe }
    override func makeLocalDictationEnvironment() -> KeyboardLocalDictation.Environment { fixture.environment }
}

@MainActor
private final class KeyboardTestHostController: UIViewController {
    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
}
