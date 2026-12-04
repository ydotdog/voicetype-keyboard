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

    @Test func keyboardLayoutKeepsTextControlsUsableAtCompactAndWideWidths() throws {
        try withCleanStores {
            // Still images must capture the final measured state, not the first
            // frame of a UIKit transition whose bars are entering the hierarchy.
            let animationsWereEnabled = UIView.areAnimationsEnabled
            UIView.setAnimationsEnabled(false)
            defer { UIView.setAnimationsEnabled(animationsWereEnabled) }
            let pasteboard = try privatePasteboard()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            pasteboard.string = "Copied text"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceTypeUIReview", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // 466, 669 and 951 pt approximate iPhone Duo: closed, open in
            // portrait and open in landscape.
            for width in [320, 390, 466, 669, 768, 951] {
                for (styleName, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
                    var transcribingHeight: CGFloat = 0
                    for (stateName, mode) in [("off", RecordingBridgeMode.standard), ("ready", .keyboardReady), ("recording", .keyboardRecording), ("transcribing", .transcribing), ("streaming", .transcribing), ("access", .keyboardReady)] {
                        setBridge(mode)
                        if stateName == "streaming" {
                            PartialTranscriptStore.publish("Let's move the design review to Thursday afternoon so everyone can join",
                                                           sessionID: "keyboard-lifecycle-test")
                        } else {
                            PartialTranscriptStore.clear()
                        }
                        let controller = FixtureKeyboardController()
                        controller.fullAccess = stateName != "access"
                        controller.pasteboard = pasteboard
                        controller.proxy.testDocumentIdentifier = UUID()
                        controller.proxy.testKeyboardAppearance = style == .dark ? .dark : .light
                        try withVisibleController(controller) {
                            if stateName == "access" {
                                try control("keyboard.primaryAction", in: controller).sendActions(for: .touchUpInside)
                            }
                            if stateName == "recording" {
                                // Known synthetic meter samples for visual QA;
                                // production obtains these from AVAudioRecorder.
                                let base = Date().addingTimeInterval(-0.2)
                                for (index, level) in [0.18, 0.28, 0.45, 0.78, 0.94, 0.68, 0.52, 0.84, 0.70, 0.76].enumerated() {
                                    setBridge(.keyboardRecording, audioLevel: level,
                                              peak: min(1, level + 0.1),
                                              updatedAt: base.addingTimeInterval(Double(index) * 0.018))
                                    controller.textDidChange(nil)
                                }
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
            setBridge(.keyboardRecording, audioLevel: 0.6)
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
                let link = try #require(controller.waveformDisplayLink)
                releasedDisplayLink = link
                let activeTimer = try #require(controller.refreshTimer)
                // Tear down without viewWillDisappear to mirror sudden extension kill.
                controller.willMove(toParent: nil)
                controller.view.removeFromSuperview()
                controller.removeFromParent()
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
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.isReduceMotionEnabledOverride = false
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                #expect(controller.refreshTimer?.timeInterval == 0.25)
                #expect(controller.waveformDisplayLink == nil)
                let action = try control("keyboard.primaryAction", in: controller)
                let minHeight = KeyboardAudioWaveformView.minimumBarHeight
                let centerIndex = KeyboardAudioWaveformView.barCount / 2

                setBridge(.keyboardRecording, audioLevel: 0.25, peak: 0.35)
                controller.textDidChange(nil)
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

                // Louder speech with a sharp peak rises rapidly across the sculpted bell.
                let now = Date()
                setBridge(.keyboardRecording, audioLevel: 0.9, peak: 1.0, updatedAt: now.addingTimeInterval(-0.08))
                controller.textDidChange(nil)
                for _ in 0..<3 { controller.advanceWaveformFrame(dt: 1.0 / 60.0) }
                let loud = wave.renderedBarHeights
                #expect(loud[centerIndex] > quiet[centerIndex])
                #expect(loud[centerIndex] > loud[0])
                #expect(abs(loud[0] - loud[KeyboardAudioWaveformView.barCount - 1]) < 0.01)
                #expect(action.accessibilityLabel == "Tap to finish recording")
                #expect(action === (try control("keyboard.primaryAction", in: controller)))

                // Silence glides smoothly down and settles cleanly to motionless resting dots.
                let silenceBase = Date().addingTimeInterval(-0.06)
                setBridge(.keyboardRecording, audioLevel: 0, peak: 0, updatedAt: silenceBase)
                controller.textDidChange(nil)
                controller.advanceWaveformFrame(dt: 1.0 / 60.0)
                let midRelease = wave.renderedBarHeights[centerIndex]
                #expect(midRelease < loud[centerIndex] && midRelease > minHeight)
                for frame in 1...55 {
                    setBridge(.keyboardRecording, audioLevel: 0, peak: 0,
                              updatedAt: silenceBase.addingTimeInterval(Double(frame) * 0.001))
                    controller.advanceWaveformFrame(dt: 1.0 / 60.0)
                }
                let settled = wave.renderedBarHeights
                #expect(settled.allSatisfy { abs($0 - minHeight) <= 0.01 })
                // Further silent frames never invent idle motion.
                for _ in 0..<10 { controller.advanceWaveformFrame(dt: 1.0 / 60.0) }
                #expect(wave.renderedBarHeights == settled)

                // Tapping the waveform pill stops recording and tears down the display link immediately.
                setBridge(.keyboardRecording, audioLevel: 1, peak: 1, updatedAt: Date())
                controller.textDidChange(nil)
                controller.advanceWaveformFrame(dt: 1.0 / 60.0)
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)
                action.sendActions(for: .touchUpInside)
                #expect(RecordingBridgeStore.latestCommand?.action == .stopClip)
                #expect(action.accessibilityLabel == "Transcribing")
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer?.timeInterval == 0.25)
            }
        }
    }

    @Test func waveformClearsWhenSamplesStallAccessIsRevokedOrKeyboardLeaves() throws {
        try withCleanStores {
            setBridge(.keyboardRecording, audioLevel: 1, peak: 1)
            let controller = FixtureKeyboardController()
            controller.isReduceMotionEnabledOverride = false
            controller.proxy.testDocumentIdentifier = UUID()
            let minHeight = KeyboardAudioWaveformView.minimumBarHeight
            let centerIndex = KeyboardAudioWaveformView.barCount / 2
            try withVisibleController(controller) {
                controller.view.layoutIfNeeded()
                let wave = try #require(descendant("keyboard.audioWaveform", in: controller.view) as? KeyboardAudioWaveformView)
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)
                #expect(controller.waveformDisplayLink != nil)

                // Stalled producer resets immediately.
                setBridge(.keyboardRecording, audioLevel: 1, peak: 1, updatedAt: Date().addingTimeInterval(-1))
                controller.textDidChange(nil)
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })

                // Fresh sample resumes.
                setBridge(.keyboardRecording, audioLevel: 1, peak: 1)
                controller.textDidChange(nil)
                #expect(wave.renderedBarHeights[centerIndex] > minHeight)

                // Revoking Full Access resets immediately and stops the display link.
                controller.fullAccess = false
                controller.textDidChange(nil)
                #expect(wave.renderedBarHeights.allSatisfy { abs($0 - minHeight) <= 0.01 })
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer?.timeInterval == 0.25)

                // Restoring Full Access resumes live waveform.
                controller.fullAccess = true
                controller.textDidChange(nil)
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
            setBridge(.keyboardRecording, audioLevel: 0.7, peak: 0.9)
            let controller = FixtureKeyboardController()
            controller.isReduceMotionEnabledOverride = true
            controller.proxy.testDocumentIdentifier = UUID()
            let minHeight = KeyboardAudioWaveformView.minimumBarHeight
            let centerIndex = KeyboardAudioWaveformView.barCount / 2
            try withVisibleController(controller) {
                let wave = try #require(descendant("keyboard.audioWaveform", in: controller.view) as? KeyboardAudioWaveformView)
                #expect(controller.waveformDisplayLink == nil)
                #expect(controller.refreshTimer?.timeInterval == 0.12)
                let active = wave.renderedBarHeights
                #expect(active[centerIndex] > active[0])
                #expect(active[0] > minHeight)

                setBridge(.keyboardRecording, audioLevel: 0, peak: 0, updatedAt: Date().addingTimeInterval(0.05))
                controller.textDidChange(nil)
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
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.loadViewIfNeeded()
            #expect(controller.isViewLoaded)
            try withVisibleController(controller) {
                controller.textDidChange(nil)
                let action = try control("keyboard.primaryAction", in: controller)
                #expect(!action.isEnabled)
                action.sendActions(for: .touchUpInside)
                try control("keyboard.return", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.delete", in: controller).sendActions(for: .touchUpInside)
                #expect(RecordingBridgeStore.latestCommand == nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(controller.proxy.deleteCount == 0)
            }
        }
    }

    @Test func recordingInAVisibleDocumentInsertsExactlyOnce() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                try startAndStopClip(controller)
                let snapshot = completeTranscript()
                controller.textDidChange(nil)
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts == [snapshot.text])
                #expect(!KeyboardAutoInsertStore.shouldInsert(snapshot))
            }
        }
    }

    @Test func transcribingPreviewsHeardTextButInsertsOnlyTheFinalTranscript() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view) as? UILabel)
                #expect(preview.isHidden)
                try startAndStopClip(controller)
                PartialTranscriptStore.publish("Text from another keyboard", sessionID: "another-keyboard-session")
                controller.textDidChange(nil)
                #expect(preview.isHidden)

                PartialTranscriptStore.publish("Keyboard regres", sessionID: "keyboard-lifecycle-test")
                controller.textDidChange(nil)
                #expect(!preview.isHidden)
                #expect(preview.text == "Keyboard regres")
                #expect(preview.accessibilityValue == "Keyboard regres")
                PartialTranscriptStore.publish("Keyboard regression trans", sessionID: "keyboard-lifecycle-test")
                controller.textDidChange(nil)
                #expect(preview.text == "Keyboard regression trans")
                #expect(controller.proxy.insertedTexts.isEmpty)

                // The app clears the heard text before it publishes the transcript.
                PartialTranscriptStore.clear()
                let snapshot = completeTranscript()
                controller.textDidChange(nil)
                controller.textDidChange(nil)
                #expect(preview.isHidden)
                #expect(controller.proxy.insertedTexts == [snapshot.text])
            }
        }
    }

    @Test func heardTextShowsOnlyWhileAClipIsRecordedOrTranscribedWithFullAccess() throws {
        try withCleanStores {
            setBridge(.transcribing)
            PartialTranscriptStore.publish("Heard so far", sessionID: "keyboard-lifecycle-test")
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view) as? UILabel)
                #expect(!preview.isHidden)
                controller.fullAccess = false
                controller.textDidChange(nil)
                #expect(preview.isHidden)
                controller.fullAccess = true
                controller.textDidChange(nil)
                #expect(!preview.isHidden)
                // Text the app never cleared, as after a crash, stays out of a ready keyboard.
                setBridge(.keyboardReady)
                controller.textDidChange(nil)
                #expect(preview.isHidden)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func liveRecordingPreviewsHeardTextBeforeTheClipStops() throws {
        try withCleanStores {
            setBridge(.keyboardRecording)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let preview = try #require(descendant("keyboard.partialTranscript", in: controller.view) as? UILabel)
                // A clip that is uploaded when it stops has no text yet.
                #expect(preview.isHidden)
                PartialTranscriptStore.publish("Heard while speaking", sessionID: "keyboard-lifecycle-test")
                controller.textDidChange(nil)
                #expect(!preview.isHidden)
                #expect(preview.text == "Heard while speaking")
                setBridge(.transcribing)
                controller.textDidChange(nil)
                #expect(preview.text == "Heard while speaking")
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func recoveredHistoryCannotEnterANewlyArmedKeyboardRecording() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let action = try control("keyboard.primaryAction", in: controller)
                action.sendActions(for: .touchUpInside)
                // A retry can finish after the keyboard arms but before the
                // containing app receives its start command.
                let recovered = TranscriptSnapshot(id: UUID().uuidString, text: "Older recovered clip", createdAt: Date(), chargeText: nil)
                SharedTranscriptStore.appendHistory(recovered)
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(SharedTranscriptStore.latest.id.isEmpty)
                #expect(SharedTranscriptStore.history.map(\.id) == [recovered.id])
                setBridge(.keyboardRecording)
                controller.textDidChange(nil)
                action.sendActions(for: .touchUpInside)
                let current = completeTranscript()
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts == [current.text])
                #expect(SharedTranscriptStore.history.map(\.id) == [current.id, recovered.id])
            }
        }
    }

    @Test func disposableMeterRejectsOtherSessionsAndExpiredSamples() {
        withCleanStores {
            let now = Date()
            RecordingAudioLevelStore.publish(sessionID: "current", level: 1.5, peak: 2.0, at: now)
            let clamped = RecordingAudioLevelStore.latest(for: "current", at: now)
            #expect(clamped?.level == 1)
            #expect(clamped?.peak == 1)
            RecordingAudioLevelStore.publish(sessionID: "current", level: 0.4, peak: 0.85, at: now)
            let active = RecordingAudioLevelStore.latest(for: "current", at: now)
            #expect(active?.level == 0.4)
            #expect(active?.peak == 0.85)
            #expect(RecordingAudioLevelStore.latest(for: "previous", at: now) == nil)
            #expect(RecordingAudioLevelStore.latest(for: "current", at: now.addingTimeInterval(0.4)) == nil)
            #expect(RecordingAudioLevelStore.latest(for: "current", at: now.addingTimeInterval(-0.2)) == nil)
            RecordingAudioLevelStore.publish(sessionID: "current", level: .nan, peak: .infinity, at: now)
            let sanitized = RecordingAudioLevelStore.latest(for: "current", at: now)
            #expect(sanitized?.level == 0)
            #expect(sanitized?.peak == 0)
            RecordingAudioLevelStore.clear()
            #expect(RecordingAudioLevelStore.latest(for: "current", at: now) == nil)
        }
    }

    @Test func audioLevelMeterGatesRoomNoiseAndRespondsToTransientPeaks() {
        // Quiet room ambient noise stays cleanly at zero.
        #expect(RecordingAudioLevelMeter.measure(averagePower: -160, peakPower: -160) == .zero)
        #expect(RecordingAudioLevelMeter.measure(averagePower: -52, peakPower: -45) == .zero)
        #expect(RecordingAudioLevelMeter.measure(averagePower: .nan, peakPower: -10) == .zero)

        // Speech levels increase monotonically and hit full range on loud speech.
        let soft = RecordingAudioLevelMeter.measure(averagePower: -34, peakPower: -24)
        let normal = RecordingAudioLevelMeter.measure(averagePower: -24, peakPower: -14)
        let loud = RecordingAudioLevelMeter.measure(averagePower: -8, peakPower: -4)
        #expect(soft.level > 0.2 && soft.level < normal.level)
        #expect(normal.level > 0.5 && normal.level < loud.level)
        #expect(loud.level == 1 && loud.peak == 1)

        // A sharp syllable onset (high peak while average lags behind) lifts immediately.
        let steadyQuiet = RecordingAudioLevelMeter.measure(averagePower: -42, peakPower: -42)
        let onsetTransient = RecordingAudioLevelMeter.measure(averagePower: -42, peakPower: -14)
        #expect(onsetTransient.level > steadyQuiet.level + 0.3)
        #expect(onsetTransient.peak > onsetTransient.level)
    }

    @Test func anAppearanceCallbackWithoutAWindowCannotArmRecording() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            controller.loadViewIfNeeded()
            setVisible(true, controller: controller)
            defer { setVisible(false, controller: controller) }
            let action = try control("keyboard.primaryAction", in: controller)
            #expect(controller.view.window == nil)
            #expect(!action.isEnabled)
            action.sendActions(for: .touchUpInside)
            #expect(RecordingBridgeStore.latestCommand == nil)
        }
    }

    @Test func revokingFullAccessDisarmsThePendingTranscript() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                try startAndStopClip(controller)
                controller.fullAccess = false
                let snapshot = completeTranscript()
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(!KeyboardAutoInsertStore.shouldInsert(snapshot))
                controller.fullAccess = true
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func missingIdentityAfterStopDisarmsInsertionEvenWhenTheSameFieldReturns() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            let identifier = UUID()
            controller.proxy.testDocumentIdentifier = identifier
            try withVisibleController(controller) {
                try startAndStopClip(controller)
                controller.proxy.testDocumentIdentifier = nil
                let snapshot = completeTranscript()
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
                #expect(!KeyboardAutoInsertStore.shouldInsert(snapshot))
                controller.proxy.testDocumentIdentifier = identifier
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func switchingDocumentsNeverInsertsThePreviousFieldsTranscript() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                try startAndStopClip(controller)
                controller.proxy.testDocumentIdentifier = UUID()
                _ = completeTranscript()
                controller.textDidChange(nil)
                #expect(controller.proxy.insertedTexts.isEmpty)
            }
        }
    }

    @Test func disappearingBeforeTheResultPreventsInsertionAndKeyActions() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                try startAndStopClip(controller)
                setVisible(false, controller: controller)
                _ = completeTranscript()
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

    @Test func withoutFullAccessBasicKeysWorkAndMicrophoneShowsManualInstructions() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.fullAccess = false
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let action = try control("keyboard.primaryAction", in: controller)
                #expect(action.isEnabled)
                #expect(action.accessibilityLabel == "Show Full Access instructions")
                action.sendActions(for: .touchUpInside)
                #expect(action.accessibilityHint?.contains("Settings → General → Keyboard") == true)
                #expect(RecordingBridgeStore.latestCommand == nil)
                try control("keyboard.return", in: controller).sendActions(for: .touchUpInside)
                try control("keyboard.delete", in: controller).sendActions(for: .touchUpInside)
                #expect(controller.proxy.insertedTexts == ["\n"])
                #expect(controller.proxy.deleteCount == 1)
            }
        }
    }

    @Test func microphoneOffOffersAnUnobstructedSystemAppLink() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let action = try control("keyboard.primaryAction", in: controller)
                #expect(action.isHidden)
                #expect(!action.isEnabled)
                let link = try #require(descendant("keyboard.openApp", in: controller.view))
                #expect(!link.isHidden)
                let activationURL = try #require(controller.keyboardActivationURL)
                #expect(activationURL.scheme == "voicetype")
                #expect(activationURL.host == "keyboard")
                controller.view.layoutIfNeeded()
                let point = link.convert(CGPoint(x: link.bounds.midX, y: link.bounds.midY), to: controller.view)
                let hit = try #require(controller.view.hitTest(point, with: nil))
                #expect(hit === link || hit.isDescendant(of: link))
                #expect(!hit.isDescendant(of: action))
                action.sendActions(for: .touchUpInside)
                let notice = try #require(descendant("keyboard.helper", in: controller.view))
                #expect(notice.isHidden)
                #expect(RecordingBridgeStore.latestCommand == nil)
                setBridge(.keyboardReady)
                controller.textDidChange(nil)
                #expect(link.isHidden)
                #expect(!action.isHidden && action.isEnabled)
                #expect(controller.keyboardActivationURL == nil)
                #expect(!KeyboardMicActivationStore.shared.consume(activationURL))
            }
        }
    }

    @Test func appLaunchDisappearancePreservesTheLinkUntilItIsConsumed() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            controller.loadViewIfNeeded()
            #expect(controller.keyboardActivationURL == nil)
            try withVisibleController(controller) {
                let url = try #require(controller.keyboardActivationURL)
                setVisible(false, controller: controller)
                // A normal Link launch hides the keyboard before onOpenURL may
                // reach the containing app. The request must survive that gap.
                #expect(KeyboardMicActivationStore.shared.consume(url))
                #expect(!KeyboardMicActivationStore.shared.consume(url))
                setVisible(true, controller: controller)
                let replacement = try #require(controller.keyboardActivationURL)
                #expect(replacement != url)
                #expect(KeyboardMicActivationStore.shared.consume(replacement))
            }
        }
    }

    @Test func missingOrRevokedFullAccessCannotIssueAnActivationLink() throws {
        try withCleanStores {
            let controller = FixtureKeyboardController()
            controller.fullAccess = false
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let link = try #require(descendant("keyboard.openApp", in: controller.view))
                #expect(link.isHidden)
                #expect(controller.keyboardActivationURL == nil)
                controller.fullAccess = true
                controller.textDidChange(nil)
                let url = try #require(controller.keyboardActivationURL)
                #expect(!link.isHidden)
                controller.fullAccess = false
                controller.textDidChange(nil)
                #expect(link.isHidden)
                #expect(controller.keyboardActivationURL == nil)
                #expect(!KeyboardMicActivationStore.shared.consume(url))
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
            setBridge(.keyboardReady)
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
            setBridge(.keyboardReady)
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

    @Test func failedClipNoticeShowsOnceAcrossRefreshesAndKeyboardInstances() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                try startAndStopClip(controller)
                let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)
                #expect(helper.isHidden)
                // The app publishes the notice just before it returns to ready.
                KeyboardFailureNoticeStore.publish(.savedInHistory)
                controller.textDidChange(nil)
                #expect(helper.text == "Couldn't transcribe — saved in History")
                #expect(!helper.isHidden)
                setBridge(.keyboardReady)
                controller.textDidChange(nil)
                controller.textDidChange(nil)
                #expect(helper.text == "Couldn't transcribe — saved in History")
                #expect(!helper.isHidden)
            }
            let next = FixtureKeyboardController()
            next.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(next) {
                let helper = try #require(descendant("keyboard.helper", in: next.view) as? UILabel)
                #expect(helper.isHidden)
            }
            #expect(KeyboardFailureNoticeStore.claimUnshown() == nil)
        }
    }

    @Test func failureNoticeWaitsForTheVisibleKeyboardAndExpires() throws {
        try withCleanStores {
            setBridge(.keyboardReady)
            let controller = FixtureKeyboardController()
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)
                setVisible(false, controller: controller)
                KeyboardFailureNoticeStore.publish(.noSpeech)
                controller.textDidChange(nil)
                #expect(helper.isHidden)
                setVisible(true, controller: controller)
                #expect(helper.text == "No speech detected — nothing charged")
                #expect(!helper.isHidden)
            }

            // A notice from a clip the user left long ago describes nothing
            // they just did, so a later keyboard drops it.
            KeyboardFailureNoticeStore.publish(.savedInHistory,
                                               at: Date().addingTimeInterval(-(KeyboardFailureNoticeStore.lifetime + 1)))
            let later = FixtureKeyboardController()
            later.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(later) {
                let helper = try #require(descendant("keyboard.helper", in: later.view) as? UILabel)
                #expect(helper.isHidden)
            }
        }
    }

    @Test func stateChangesClearOnlyTheNoticesTheyOwn() throws {
        try withCleanStores { try withPrivatePasteboard { pasteboard in
            setBridge(.keyboardRecording)
            let controller = FixtureKeyboardController()
            controller.pasteboard = pasteboard
            controller.proxy.testDocumentIdentifier = UUID()
            try withVisibleController(controller) {
                let helper = try #require(descendant("keyboard.helper", in: controller.view) as? UILabel)
                pasteboard.items = []
                try control("keyboard.paste", in: controller).sendActions(for: .touchUpInside)
                #expect(helper.text == "The clipboard has no text to paste.")
                // Refreshes during recording and transcribing, and the return
                // to ready, all leave a timed notice to its own timer.
                for mode in [RecordingBridgeMode.keyboardRecording, .transcribing, .keyboardReady] {
                    setBridge(mode)
                    controller.textDidChange(nil)
                    #expect(helper.text == "The clipboard has no text to paste.")
                    #expect(!helper.isHidden)
                }

                // A status notice still clears once the state it explains changes.
                controller.fullAccess = false
                controller.textDidChange(nil)
                try control("keyboard.primaryAction", in: controller).sendActions(for: .touchUpInside)
                #expect(helper.text == "Settings → General → Keyboard → Keyboards → VoiceType → Allow Full Access.")
                controller.fullAccess = true
                setBridge(.keyboardRecording)
                controller.textDidChange(nil)
                #expect(helper.isHidden)
            }
        } }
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

    private func startAndStopClip(_ controller: FixtureKeyboardController) throws {
        let action = try control("keyboard.primaryAction", in: controller)
        #expect(action.isEnabled)
        action.sendActions(for: .touchUpInside)
        #expect(RecordingBridgeStore.latestCommand?.action == .startClip)
        setBridge(.keyboardRecording)
        controller.textDidChange(nil)
        #expect(action.isEnabled)
        action.sendActions(for: .touchUpInside)
        #expect(RecordingBridgeStore.latestCommand?.action == .stopClip)
        setBridge(.transcribing)
        controller.textDidChange(nil)
    }

    private func setBridge(_ mode: RecordingBridgeMode, audioLevel: Double = 0, peak: Double? = nil, updatedAt: Date = Date()) {
        if mode == .keyboardRecording {
            RecordingAudioLevelStore.publish(sessionID: "keyboard-lifecycle-test", level: audioLevel, peak: peak, at: updatedAt)
        } else {
            RecordingAudioLevelStore.clear()
        }
        RecordingBridgeStore.state = RecordingBridgeState(
            sessionID: "keyboard-lifecycle-test", isRecording: mode == .keyboardRecording,
            startedAt: Date(), updatedAt: updatedAt, durationLimit: .fiveMinutes, mode: mode,
            audioLevel: audioLevel
        )
    }

    private func completeTranscript() -> TranscriptSnapshot {
        let snapshot = TranscriptSnapshot(id: UUID().uuidString, text: "Keyboard regression transcript", createdAt: Date(), chargeText: nil)
        SharedTranscriptStore.latest = snapshot
        setBridge(.keyboardReady)
        return snapshot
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
        }
        try body()
    }

    private func setVisible(_ visible: Bool, controller: UIViewController) {
        controller.beginAppearanceTransition(visible, animated: false)
        controller.endAppearanceTransition()
    }

    private func withCleanStores(body: () throws -> Void) rethrows {
        RecordingAudioLevelStore.clear()
        PartialTranscriptStore.clear()
        defer {
            RecordingAudioLevelStore.clear()
            PartialTranscriptStore.clear()
        }
        let keys = ["latestTranscript", "transcriptHistory", "recordingBridgeState", "recordingBridgeCommand",
                    "keyboardAutoInsertBaselineTranscriptID", "keyboardAutoInsertLastInsertedTranscriptID",
                    "keyboardFailureNotice", "keyboardFailureNoticeShownID"]
        let defaults = UserDefaults(suiteName: AppConstants.appGroup)!
        let previous = keys.map { defaults.object(forKey: $0) }
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.synchronize()
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            defaults.synchronize()
        }
        try body()
    }

    private func withCleanStores(body: () async throws -> Void) async rethrows {
        RecordingAudioLevelStore.clear()
        PartialTranscriptStore.clear()
        defer {
            RecordingAudioLevelStore.clear()
            PartialTranscriptStore.clear()
        }
        let keys = ["latestTranscript", "transcriptHistory", "recordingBridgeState", "recordingBridgeCommand",
                    "keyboardAutoInsertBaselineTranscriptID", "keyboardAutoInsertLastInsertedTranscriptID",
                    "keyboardFailureNotice", "keyboardFailureNoticeShownID"]
        let defaults = UserDefaults(suiteName: AppConstants.appGroup)!
        let previous = keys.map { defaults.object(forKey: $0) }
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.synchronize()
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            defaults.synchronize()
        }
        try await body()
    }
}

@MainActor
private final class FixtureKeyboardController: KeyboardViewController {
    let proxy = KeyboardTestDocumentProxy()
    var fullAccess = true
    var showGlobe = false
    override var textDocumentProxy: any UITextDocumentProxy { proxy }
    override var hasFullAccess: Bool { fullAccess }
    override var needsInputModeSwitchKey: Bool { showGlobe }
    // These tests cover dictation through the app. Whether this simulator
    // could record inside the keyboard must not change what they see.
    override func makeLocalDictationEnvironment() -> KeyboardLocalDictation.Environment { .unavailable }
}

@MainActor
private final class KeyboardTestHostController: UIViewController {
    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
}
