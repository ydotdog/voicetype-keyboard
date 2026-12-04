import UIKit
import SwiftUI

@MainActor
class KeyboardViewController: UIInputViewController, UIInputViewAudioFeedback {
    private let viewModel = KeyboardViewModel()
    private(set) var refreshTimer: Timer?
    private(set) var waveformDisplayLink: CADisplayLink?
    private var lastDisplayLinkTimestamp: CFTimeInterval = 0
    private var lastMeterReadUptime: TimeInterval = 0
    private var lastStateRefreshAt: TimeInterval = 0
    private var pendingAction: PendingKeyboardAction?
    private var pendingActionStartedAt: Date?
    private var actionNotice: KeyboardNotice?
    private let pendingActionTimeout: TimeInterval = 4

    private let backdropView = UIInputView(frame: .zero, inputViewStyle: .keyboard)
    private let contentView = UIView()
    private let topRow = UIStackView()
    private let brandStack = UIStackView()
    private let markView = KeyboardMarkView()
    private let wordmarkLabel = UILabel()
    private let promptLabel = UILabel()
    private let actionControl = KeyboardActionControl()
    private let actionStack = UIStackView()
    private let micImageView = UIImageView()
    private let actionTitleLabel = UILabel()
    let waveformView = KeyboardAudioWaveformView()
    private var waveSessionID: String?
    private var waveUpdatedAt: TimeInterval?
    private var reduceMotionObserver: NSObjectProtocol?
    var isReduceMotionEnabledOverride: Bool?
    private let helperLabel = UILabel()
    private var openAppController: UIHostingController<KeyboardOpenAppLink>?
    private(set) var keyboardActivationURL: URL?
    private var activationPreparedAt: TimeInterval?
    private var issuedActivationURLs: [URL] = []
    private let bottomRow = UIStackView()
    private let pasteButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)
    private let nextKeyboardButton = UIButton(type: .system)
    private let keyFeedback = UIImpactFeedbackGenerator(style: .light)
    private let actionFeedback = UIImpactFeedbackGenerator(style: .medium)
    private var deleteRepeatTimer: Timer?
    private var noticeClearTask: Task<Void, Never>?
    private var deleteRepeatDocumentIdentifier: UUID?
    private var styleTraitRegistration: UITraitChangeRegistration?
    private var renderedUIState: KeyboardUIState?
    private var isKeyboardVisible = false
    private var activeDocumentIdentifier: UUID?
    private var insertionDocumentIdentifier: UUID?
    /// Records and transcribes inside the keyboard when the app isn't holding
    /// the microphone for it.
    private var localDictation: KeyboardLocalDictation?
    /// The field a clip recorded here is typed into. Cleared when the user
    /// moves to another field, so the text then only goes to History.
    private var localInsertionDocumentIdentifier: UUID?
    /// When a press on the main control started a clip. A press held past
    /// `holdToTalkThreshold` ends the clip on release; a quick tap leaves it
    /// recording until the next tap.
    private var pressStartedClipAt: TimeInterval?
    /// The user let go before the app confirmed the clip had started.
    private var stopsClipOnceStarted = false
    var holdToTalkThreshold: TimeInterval = 0.4
    private var keyboardHeightConstraint: NSLayoutConstraint?
    private var helperHeightConstraint: NSLayoutConstraint?

    /// The clipboard the Paste key reads. Tests substitute a private named
    /// pasteboard so they never read the shared one, which prompts.
    var pasteboard: UIPasteboard = .general

    /// Whether there is text to paste, which is when the Paste key shows.
    /// Asking whether the clipboard holds text does not read it, so iOS shows
    /// no paste notice. Without Full Access the keyboard cannot see the
    /// clipboard at all.
    private var clipboardHasText: Bool { hasFullAccess && pasteboard.hasStrings }

    private let palette = KeyboardPalette()
    private let keyboardHeight: CGFloat = 160

    var enableInputClicksWhenVisible: Bool {
        true
    }

    isolated deinit {
        // A host can tear down its extension without a disappearance callback.
        // The run loop retains scheduled timers and display links even when their owner is gone.
        refreshTimer?.invalidate()
        waveformDisplayLink?.invalidate()
        deleteRepeatTimer?.invalidate()
        noticeClearTask?.cancel()
        if let reduceMotionObserver {
            NotificationCenter.default.removeObserver(reduceMotionObserver)
        }
    }

    /// What recording inside the keyboard runs on. Tests substitute their own.
    func makeLocalDictationEnvironment() -> KeyboardLocalDictation.Environment {
        .live
    }

    private var localPhase: KeyboardLocalDictation.Phase {
        localDictation?.phase ?? .idle
    }

    /// The app is holding the microphone for the keyboard, or working on a
    /// clip it recorded. The keyboard then dictates through the app.
    private var isAppSessionActive: Bool {
        viewModel.isKeyboardReady || viewModel.isKeyboardRecording || viewModel.isTranscribing
    }

    /// The keyboard records by itself: a clip is under way here, or one can
    /// start. Otherwise the main control is the link that opens the app.
    private var dictatesLocally: Bool {
        guard hasFullAccess, !isAppSessionActive, pendingAction == nil else { return false }
        if localPhase != .idle { return true }
        return !viewModel.isRecording && localDictation?.isAvailable == true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The big VoiceType control is the dictation key. Declaring it hides
        // the system dictation microphone below the keyboard.
        hasDictationKey = true
        styleTraitRegistration = registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (controller: KeyboardViewController, _: UITraitCollection) in
            controller.applyPalette()
            controller.updateUI(force: true)
        }
        reduceMotionObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncWaveformMotionMode()
            }
        }
        setupKeyboard()
        let dictation = KeyboardLocalDictation(environment: makeLocalDictationEnvironment())
        dictation.hostView = view
        dictation.onChange = { [weak self] in self?.updateUI() }
        dictation.onOutcome = { [weak self] in self?.finishLocalClip($0) }
        localDictation = dictation
        refreshKeyboardState()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshKeyboardState()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        refreshKeyboardState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Send it again once on screen. The host records the flag on its
        // current keyboard, which can still be the previous one at load time.
        hasDictationKey = true
        isKeyboardVisible = true
        // Returning after a previous launch gets a fresh single-use capability.
        keyboardActivationURL = nil
        activationPreparedAt = nil
        refreshKeyboardState()
        prepareHaptics()
        startRefreshing()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        nextKeyboardButton.isHidden = !needsInputModeSwitchKey
        updateKeyboardChrome()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isKeyboardVisible = false
        activeDocumentIdentifier = nil
        stopDeleteRepeat()
        stopRefreshing()
        resetWaveform()
        // Sever auto-insert when the keyboard leaves this field so a transcript
        // finished later cannot land in another app's text field.
        clearAutoInsert()
        setPendingAction(nil)
        pressStartedClipAt = nil
        stopsClipOnceStarted = false
        localInsertionDocumentIdentifier = nil
        localDictation?.keyboardWillDisappear()
    }

    private func applyKeyboardAppearanceOverride() {
        guard activeDocumentIdentifier != nil else { return }
        let style: UIUserInterfaceStyle
        switch textDocumentProxy.keyboardAppearance ?? .default {
        case .dark:
            style = .dark
        case .light:
            style = .light
        default:
            style = .unspecified
        }
        guard overrideUserInterfaceStyle != style else { return }
        overrideUserInterfaceStyle = style
    }

    private func setupKeyboard() {
        // Match the system keyboard exactly by rendering the real keyboard
        // material (UIInputView with the .keyboard style) behind everything and
        // keeping every other layer transparent. A hardcoded color can never
        // match the translucent system background, which is what produced the
        // visible color seams against the system keyboard chrome and top edge.
        view.backgroundColor = .clear
        view.isOpaque = false
        view.clipsToBounds = false
        inputView?.backgroundColor = .clear
        view.insetsLayoutMarginsFromSafeArea = false

        backdropView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backdropView)
        NSLayoutConstraint.activate([
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        let height = view.heightAnchor.constraint(equalToConstant: keyboardHeight)
        height.priority = .defaultHigh
        height.isActive = true
        keyboardHeightConstraint = height

        contentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.backgroundColor = .clear
        contentView.layer.cornerCurve = .continuous
        contentView.layer.maskedCorners = []
        contentView.layer.masksToBounds = false
        view.addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: view.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        setupTopRow()
        setupActionArea()
        setupOpenAppLink()
        setupBottomRow()
        applyPalette()
    }

    private func updateKeyboardChrome() {
        contentView.layer.cornerRadius = 0
        view.backgroundColor = .clear
        inputView?.backgroundColor = .clear
        contentView.backgroundColor = .clear
    }

    private func applyPalette() {
        view.backgroundColor = .clear
        inputView?.backgroundColor = .clear
        contentView.backgroundColor = .clear
        wordmarkLabel.attributedText = wordmark()
        promptLabel.textColor = palette.inkSoft
        helperLabel.textColor = palette.muted
        actionTitleLabel.textColor = palette.keySurface
        returnButton.backgroundColor = palette.keySurface
        returnButton.setTitleColor(palette.ink, for: .normal)
        pasteButton.backgroundColor = palette.keyGray
        pasteButton.tintColor = palette.inkSoft
        deleteButton.backgroundColor = palette.keyGray
        deleteButton.tintColor = palette.inkSoft
        nextKeyboardButton.backgroundColor = palette.keyGray
        nextKeyboardButton.tintColor = palette.inkSoft
        waveformView.barColor = palette.live
        waveformView.refreshColors()
        if shouldShowLiveWaveform {
            updateWaveformBorderGlow()
        }
        markView.setNeedsDisplay()
    }

    private func setupTopRow() {
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 12
        topRow.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(topRow)

        brandStack.axis = .horizontal
        brandStack.alignment = .center
        brandStack.spacing = 8
        brandStack.addArrangedSubview(markView)
        brandStack.addArrangedSubview(wordmarkLabel)
        markView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            markView.widthAnchor.constraint(equalToConstant: 30),
            markView.heightAnchor.constraint(equalToConstant: 25)
        ])

        wordmarkLabel.attributedText = wordmark()
        wordmarkLabel.textColor = palette.ink
        wordmarkLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        topRow.addArrangedSubview(brandStack)

        NSLayoutConstraint.activate([
            topRow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 18),
            topRow.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -18),
            topRow.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            topRow.heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    private func setupActionArea() {
        // The prompt previews the words heard so far while a clip is recorded
        // live or transcribes.
        // It shares the brand row, so it never changes the keyboard's height,
        // and it truncates from the front to keep the newest words in view.
        promptLabel.font = .systemFont(ofSize: 15, weight: .regular)
        promptLabel.textColor = palette.inkSoft
        promptLabel.textAlignment = .natural
        promptLabel.lineBreakMode = .byTruncatingHead
        promptLabel.numberOfLines = 1
        promptLabel.isHidden = true
        promptLabel.accessibilityIdentifier = "keyboard.partialTranscript"
        promptLabel.accessibilityLabel = "Heard so far"
        // Yield to the wordmark: the preview stretches and truncates, never the brand.
        promptLabel.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        promptLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        promptLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(promptLabel)

        actionControl.translatesAutoresizingMaskIntoConstraints = false
        actionControl.layer.cornerCurve = .continuous
        actionControl.layer.cornerRadius = 24
        actionControl.addTarget(self, action: #selector(actionPressed), for: .touchDown)
        actionControl.addTarget(self, action: #selector(actionReleasedInside), for: .touchUpInside)
        actionControl.addTarget(self, action: #selector(actionReleasedOutside), for: [.touchUpOutside, .touchCancel])
        installActionPressFeedback(on: actionControl)
        actionControl.isAccessibilityElement = true
        actionControl.accessibilityTraits = .button
        actionControl.accessibilityIdentifier = "keyboard.primaryAction"
        contentView.addSubview(actionControl)

        actionStack.axis = .horizontal
        actionStack.alignment = .center
        actionStack.distribution = .fill
        actionStack.spacing = 9
        actionStack.isUserInteractionEnabled = false
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionControl.addSubview(actionStack)
        NSLayoutConstraint.activate([
            actionStack.centerXAnchor.constraint(equalTo: actionControl.centerXAnchor),
            actionStack.centerYAnchor.constraint(equalTo: actionControl.centerYAnchor),
            actionStack.leadingAnchor.constraint(greaterThanOrEqualTo: actionControl.leadingAnchor, constant: 22),
            actionStack.trailingAnchor.constraint(lessThanOrEqualTo: actionControl.trailingAnchor, constant: -22)
        ])

        micImageView.contentMode = .scaleAspectFit
        micImageView.isUserInteractionEnabled = false
        micImageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            micImageView.widthAnchor.constraint(equalToConstant: 24),
            micImageView.heightAnchor.constraint(equalToConstant: 24)
        ])

        actionTitleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        actionTitleLabel.textColor = palette.keySurface
        actionTitleLabel.adjustsFontSizeToFitWidth = true
        actionTitleLabel.minimumScaleFactor = 0.72
        actionTitleLabel.isUserInteractionEnabled = false
        actionTitleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        waveformView.barColor = palette.live
        waveformView.translatesAutoresizingMaskIntoConstraints = false
        waveformView.setContentHuggingPriority(.required, for: .horizontal)
        waveformView.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Normal states need no footnote. Keep failures/permission guidance
        // visible and accessible instead of hiding actionable errors.
        helperLabel.font = .systemFont(ofSize: 13, weight: .medium)
        helperLabel.textColor = palette.muted
        helperLabel.textAlignment = .center
        helperLabel.numberOfLines = 2
        helperLabel.adjustsFontSizeToFitWidth = true
        helperLabel.minimumScaleFactor = 0.72
        helperLabel.translatesAutoresizingMaskIntoConstraints = false
        helperLabel.accessibilityIdentifier = "keyboard.helper"
        contentView.addSubview(helperLabel)

        // The control keeps its phone width on compact keyboards and grows with
        // wider ones (the open iPhone Duo, iPad, landscape) up to a cap, so it
        // stays a comfortable target instead of a small island in a wide row.
        let actionProportionalWidth = actionControl.widthAnchor.constraint(equalTo: contentView.widthAnchor, multiplier: 0.45)
        actionProportionalWidth.priority = .defaultHigh - 10
        let actionMinimumWidth = actionControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 224)
        actionMinimumWidth.priority = .defaultHigh
        let helperHeight = helperLabel.heightAnchor.constraint(equalToConstant: 0)
        helperHeightConstraint = helperHeight

        NSLayoutConstraint.activate([
            promptLabel.leadingAnchor.constraint(equalTo: topRow.trailingAnchor, constant: 12),
            promptLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -18),
            promptLabel.centerYAnchor.constraint(equalTo: topRow.centerYAnchor),

            helperLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            helperLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            helperLabel.topAnchor.constraint(equalTo: actionControl.bottomAnchor, constant: 4),
            helperHeight,

            actionControl.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            actionControl.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 24),
            actionControl.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -24),
            actionProportionalWidth,
            actionMinimumWidth,
            actionControl.widthAnchor.constraint(lessThanOrEqualToConstant: 400),
            actionControl.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 18),
            actionControl.heightAnchor.constraint(equalToConstant: 48)
        ])
    }

    private func setupBottomRow() {
        bottomRow.axis = .horizontal
        bottomRow.alignment = .center
        bottomRow.distribution = .fill
        bottomRow.spacing = 12
        bottomRow.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bottomRow)

        configureTextKey(returnButton, text: "return", accessibilityLabel: "Return")
        returnButton.accessibilityIdentifier = "keyboard.return"
        installKeyPressFeedback(on: returnButton)
        returnButton.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)
        returnButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        returnButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureIconKey(deleteButton, systemName: "delete.left", accessibilityLabel: "Delete")
        deleteButton.accessibilityIdentifier = "keyboard.delete"
        installKeyPressFeedback(on: deleteButton)
        deleteButton.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        deleteButton.setContentHuggingPriority(.required, for: .horizontal)
        deleteButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let deleteLongPress = UILongPressGestureRecognizer(target: self, action: #selector(deleteLongPressed(_:)))
        deleteLongPress.minimumPressDuration = 0.35
        deleteButton.addGestureRecognizer(deleteLongPress)

        configureIconKey(pasteButton, systemName: "doc.on.clipboard", accessibilityLabel: "Paste")
        pasteButton.accessibilityIdentifier = "keyboard.paste"
        pasteButton.accessibilityHint = "Inserts the text on the clipboard."
        installKeyPressFeedback(on: pasteButton)
        pasteButton.addTarget(self, action: #selector(pasteTapped), for: .touchUpInside)
        // Below its width constraint, which yields to the stack only while hidden.
        pasteButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        pasteButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureIconKey(nextKeyboardButton, systemName: "globe", accessibilityLabel: "Next keyboard")
        nextKeyboardButton.accessibilityIdentifier = "keyboard.nextKeyboard"
        nextKeyboardButton.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        nextKeyboardButton.isHidden = !needsInputModeSwitchKey
        bottomRow.addArrangedSubview(nextKeyboardButton)
        bottomRow.addArrangedSubview(pasteButton)
        bottomRow.addArrangedSubview(returnButton)
        bottomRow.addArrangedSubview(deleteButton)

        // UIStackView gives hidden arranged views a required zero width.
        let globeWidth = nextKeyboardButton.widthAnchor.constraint(equalToConstant: 44)
        globeWidth.priority = UILayoutPriority(999)
        let pasteWidth = pasteButton.widthAnchor.constraint(equalToConstant: 44)
        pasteWidth.priority = UILayoutPriority(999)
        pasteButton.isHidden = true
        pasteButton.alpha = 0
        // Return yields width before any 44 pt key does on narrow keyboards
        // that also show their own globe key. On wide keyboards it grows with
        // the row, up to a cap.
        let returnProportionalWidth = returnButton.widthAnchor.constraint(equalTo: contentView.widthAnchor, multiplier: 0.28)
        returnProportionalWidth.priority = .defaultHigh - 10
        let returnPreferredWidth = returnButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 160)
        returnPreferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            bottomRow.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            bottomRow.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 18),
            bottomRow.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -18),
            bottomRow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            bottomRow.heightAnchor.constraint(equalToConstant: 44),

            globeWidth,
            nextKeyboardButton.heightAnchor.constraint(equalToConstant: 44),
            pasteWidth,
            pasteButton.heightAnchor.constraint(equalToConstant: 44),
            returnProportionalWidth,
            returnPreferredWidth,
            returnButton.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            returnButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 88),
            returnButton.heightAnchor.constraint(equalToConstant: 44),
            deleteButton.widthAnchor.constraint(equalToConstant: 44),
            deleteButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    private func setupOpenAppLink() {
        // A real user-tapped SwiftUI Link uses the system URL action. Keep it
        // beside the UIKit control, whose hitTest intentionally captures taps.
        let controller = UIHostingController(rootView: makeOpenAppLink())
        openAppController = controller
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        controller.view.backgroundColor = .clear
        controller.view.accessibilityIdentifier = "keyboard.openApp"
        contentView.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: actionControl.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: actionControl.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: actionControl.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: actionControl.bottomAnchor)
        ])
        controller.didMove(toParent: self)
    }

    private func makeOpenAppLink() -> KeyboardOpenAppLink {
        KeyboardOpenAppLink(destination: keyboardActivationURL ?? URL(string: "voicetype://keyboard")!) { [weak self] in
            self?.playActionFeedback()
        }
    }

    private func refreshOpenAppActivation() {
        guard hasFullAccess, !isAppSessionActive, pendingAction == nil, !dictatesLocally else {
            issuedActivationURLs.forEach { KeyboardMicActivationStore.shared.revoke($0) }
            issuedActivationURLs.removeAll()
            keyboardActivationURL = nil
            activationPreparedAt = nil
            return
        }
        guard isKeyboardVisible, viewIfLoaded?.window != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let activationPreparedAt, now - activationPreparedAt >= 0,
           now - activationPreparedAt < 30 { return }
        activationPreparedAt = now
        keyboardActivationURL = KeyboardMicActivationStore.shared.makeURL(uptime: now)
        if let keyboardActivationURL { issuedActivationURLs.append(keyboardActivationURL) }
        // Retain the previous URL briefly: rotating the Link while a finger or
        // VoiceOver is on it must not invalidate an in-flight system open.
        while issuedActivationURLs.count > 4 {
            KeyboardMicActivationStore.shared.revoke(issuedActivationURLs.removeFirst())
        }
        openAppController?.rootView = makeOpenAppLink()
    }

    private func configureIconKey(_ button: UIButton, systemName: String, accessibilityLabel: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = palette.keyGray
        button.tintColor = palette.inkSoft
        button.layer.cornerCurve = .continuous
        button.layer.cornerRadius = 22
        button.setImage(UIImage(systemName: systemName), for: .normal)
        button.imageView?.contentMode = .scaleAspectFit
        button.accessibilityLabel = accessibilityLabel
    }

    private func configureTextKey(_ button: UIButton, text: String, accessibilityLabel: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = palette.keySurface
        button.tintColor = palette.ink
        button.layer.cornerCurve = .continuous
        button.layer.cornerRadius = 22
        button.setTitle(text, for: .normal)
        button.setTitleColor(palette.ink, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        button.accessibilityLabel = accessibilityLabel
    }

    private func wordmark() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let base = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title3)
            .withDesign(.serif) ?? UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title3)
        let voiceFont = UIFont(descriptor: base.withSymbolicTraits([]) ?? base, size: 20)
        let typeFont = UIFont(descriptor: base.withSymbolicTraits(.traitItalic) ?? base, size: 20)
        result.append(NSAttributedString(string: "Voice", attributes: [.font: voiceFont, .foregroundColor: palette.ink]))
        result.append(NSAttributedString(string: "Type", attributes: [.font: typeFont, .foregroundColor: palette.ink]))
        return result
    }

    private func prepareHaptics() {
        keyFeedback.prepare()
        actionFeedback.prepare()
    }

    // Haptics inside a keyboard extension only fire when the user has granted
    // "Allow Full Access". With it on, the pre-prepared impact generator is the
    // reliable signal; the input click and system actuation are supplements.
    // (The old code created a throwaway generator and fired it the same instant
    // it was prepared, which the Taptic Engine drops, so it added nothing.)
    private func playKeyFeedback(intensity: CGFloat = 0.85) {
        keyFeedback.impactOccurred(intensity: intensity)
        keyFeedback.prepare()
        UIDevice.current.playInputClick()
    }

    private func playActionFeedback(intensity: CGFloat = 0.9) {
        actionFeedback.impactOccurred(intensity: intensity)
        actionFeedback.prepare()
        UIDevice.current.playInputClick()
    }

    private func installKeyPressFeedback(on control: UIControl) {
        control.addTarget(self, action: #selector(keyPressBegan(_:)), for: [.touchDown, .touchDragEnter])
        control.addTarget(
            self,
            action: #selector(pressEnded(_:)),
            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
        )
    }

    private func installActionPressFeedback(on control: UIControl) {
        control.addTarget(self, action: #selector(actionPressBegan(_:)), for: [.touchDown, .touchDragEnter])
        control.addTarget(
            self,
            action: #selector(pressEnded(_:)),
            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
        )
    }

    @objc private func keyPressBegan(_ sender: UIControl) {
        playKeyFeedback()
        setPressed(true, for: sender)
    }

    @objc private func actionPressBegan(_ sender: UIControl) {
        playActionFeedback()
        setPressed(true, for: sender)
    }

    @objc private func pressEnded(_ sender: UIControl) {
        setPressed(false, for: sender)
    }

    private func setPressed(_ isPressed: Bool, for control: UIControl) {
        if UIAccessibility.isReduceMotionEnabled {
            control.transform = .identity
            control.alpha = isPressed ? 0.82 : 1
            return
        }
        UIView.animate(
            withDuration: isPressed ? 0.08 : 0.14,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            control.transform = isPressed ? CGAffineTransform(scaleX: 0.96, y: 0.96) : .identity
            control.alpha = isPressed ? 0.82 : 1
        }
    }

    private var isWaveformReduceMotionEnabled: Bool {
        isReduceMotionEnabledOverride ?? UIAccessibility.isReduceMotionEnabled
    }

    private func startRefreshing() {
        syncWaveformDisplayLink()
        let interval: TimeInterval = (shouldShowLiveWaveform && isWaveformReduceMotionEnabled) ? 0.12 : 0.25
        guard refreshTimer?.isValid != true || refreshTimer?.timeInterval != interval else { return }
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.shouldShowLiveWaveform && self.isWaveformReduceMotionEnabled,
                   ProcessInfo.processInfo.systemUptime - self.lastStateRefreshAt < 0.25 {
                    self.updateWaveform()
                } else {
                    self.refreshKeyboardState()
                }
            }
        }
        refreshTimer = timer
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
    }

    private var shouldShowLiveWaveform: Bool {
        guard isKeyboardVisible, hasFullAccess else { return false }
        if localPhase == .recording { return true }
        return viewModel.isKeyboardRecording && viewModel.recordingState.isRecording && pendingAction != .stoppingClip
    }

    private func syncWaveformMotionMode() {
        if isKeyboardVisible {
            startRefreshing()
        } else {
            stopWaveformDisplayLink()
        }
        updateWaveform()
    }

    private func syncWaveformDisplayLink() {
        let wantsDisplayLink = shouldShowLiveWaveform
            && viewIfLoaded?.window != nil
            && !isWaveformReduceMotionEnabled
        if wantsDisplayLink {
            guard waveformDisplayLink == nil else { return }
            let proxy = WaveformDisplayLinkProxy(target: self)
            let link = CADisplayLink(target: proxy, selector: #selector(WaveformDisplayLinkProxy.handleTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            lastDisplayLinkTimestamp = 0
            lastMeterReadUptime = 0
            link.add(to: .main, forMode: .common)
            waveformDisplayLink = link
        } else {
            stopWaveformDisplayLink()
        }
    }

    private func stopWaveformDisplayLink() {
        waveformDisplayLink?.invalidate()
        waveformDisplayLink = nil
        lastDisplayLinkTimestamp = 0
        lastMeterReadUptime = 0
    }

    fileprivate func handleWaveformDisplayLink(_ link: CADisplayLink) {
        let dt: TimeInterval
        if lastDisplayLinkTimestamp > 0 {
            dt = link.timestamp - lastDisplayLinkTimestamp
        } else {
            dt = max(1.0 / 120.0, link.targetTimestamp - link.timestamp)
        }
        lastDisplayLinkTimestamp = link.timestamp
        advanceWaveformFrame(dt: dt)
    }

    /// Reads the latest real audio sample (throttled to ~120 Hz max) and steps
    /// the frame-synchronized waveform physics. Exposed internally for tests.
    func advanceWaveformFrame(dt: TimeInterval = 1.0 / 60.0) {
        guard shouldShowLiveWaveform else {
            stopWaveformDisplayLink()
            resetWaveform()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if lastMeterReadUptime == 0 || now - lastMeterReadUptime >= 0.008 {
            lastMeterReadUptime = now
            guard ingestLatestWaveformSample(allowInitialStep: false) else { return }
        }
        if !isWaveformReduceMotionEnabled {
            waveformView.step(dt: dt)
            updateWaveformBorderGlow()
        }
    }

    private func updateWaveform() {
        syncWaveformDisplayLink()
        guard shouldShowLiveWaveform else {
            resetWaveform()
            return
        }
        _ = ingestLatestWaveformSample(allowInitialStep: true)
    }

    @discardableResult
    private func ingestLatestWaveformSample(allowInitialStep: Bool) -> Bool {
        // A clip recorded here is measured here; the app publishes the level
        // of a clip it records.
        let latest = localPhase == .recording
            ? localDictation?.levelSample
            : RecordingAudioLevelStore.latest(for: viewModel.recordingState.sessionID)
        guard let sample = latest else {
            // A stalled producer must not leave a frozen "live" sound signal.
            resetWaveform()
            return false
        }
        if waveSessionID != sample.sessionID {
            resetWaveform()
            waveSessionID = sample.sessionID
        }
        guard waveUpdatedAt != sample.sampledAt else { return true }
        waveUpdatedAt = sample.sampledAt

        let reduceMotion = isWaveformReduceMotionEnabled
        let immediate = reduceMotion || !UIView.areAnimationsEnabled
        let wasSilent = waveformView.currentEnvelope == 0
        waveformView.ingestSample(
            level: CGFloat(sample.level),
            peak: CGFloat(sample.peak),
            reduceMotion: reduceMotion,
            immediate: immediate
        )
        if allowInitialStep && !immediate && wasSilent && (sample.level > 0 || sample.peak > 0) {
            waveformView.step(dt: 1.0 / 60.0)
        }
        updateWaveformBorderGlow()
        return true
    }

    private func resetWaveform() {
        waveSessionID = nil
        waveUpdatedAt = nil
        waveformView.reset()
        let isRecordingClip = localPhase == .recording
            || (viewModel.isKeyboardRecording && pendingAction != .stoppingClip)
        if isRecordingClip && hasFullAccess {
            actionControl.layer.borderColor = palette.live.withAlphaComponent(0.22)
                .resolvedColor(with: traitCollection).cgColor
        }
    }

    private func updateWaveformBorderGlow() {
        guard shouldShowLiveWaveform else { return }
        let alpha = 0.22 + 0.28 * waveformView.currentEnvelope
        actionControl.layer.borderColor = palette.live.withAlphaComponent(alpha)
            .resolvedColor(with: traitCollection).cgColor
    }

    private func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        stopWaveformDisplayLink()
    }

    @MainActor
    private func refreshKeyboardState() {
        lastStateRefreshAt = ProcessInfo.processInfo.systemUptime
        updateDocumentContext()
        let wasKeyboardReady = viewModel.isKeyboardReady
        viewModel.refresh()
        if viewModel.isKeyboardReady && hasFullAccess {
            if !wasKeyboardReady { clearStatusNotice() }
        }
        if !hasFullAccess { clearAutoInsert() }
        applyKeyboardAppearanceOverride()
        updateReturnKey()
        clearResolvedPendingAction()
        stopClipHeldThroughStart()
        showUnseenFailureNotice()
        updateUI()
        guard hasFullAccess, !viewModel.isRecording, let insertionDocumentIdentifier else { return }
        guard let identifier = visibleDocumentIdentifier(),
              insertionDocumentIdentifier == identifier, identifier == activeDocumentIdentifier else {
            clearAutoInsert()
            updateDocumentContext()
            updateUI()
            return
        }
        guard KeyboardAutoInsertStore.claimForInsert(viewModel.snapshot) else { return }
        textDocumentProxy.insertText(viewModel.snapshot.text)
        self.insertionDocumentIdentifier = nil
    }

    private func visibleDocumentIdentifier() -> UUID? {
        guard isKeyboardVisible, viewIfLoaded?.window != nil else { return nil }
        // Do not read textDocumentProxy.documentIdentifier in Swift: UIKit may
        // return nil during startup/field changes despite its nonnull contract.
        return VTKeyboardDocumentIdentifier(self) as UUID?
    }

    private func updateDocumentContext() {
        let identifier = visibleDocumentIdentifier()
        if identifier == nil || activeDocumentIdentifier != identifier {
            clearAutoInsert()
            stopDeleteRepeat()
            setPendingAction(nil)
            localInsertionDocumentIdentifier = nil
        }
        activeDocumentIdentifier = identifier
    }

    private func armAutoInsert() -> Bool {
        updateDocumentContext()
        guard let identifier = activeDocumentIdentifier else { return false }
        insertionDocumentIdentifier = identifier
        KeyboardAutoInsertStore.arm(baselineTranscriptID: viewModel.snapshot.id)
        return true
    }

    private func clearAutoInsert() {
        insertionDocumentIdentifier = nil
        KeyboardAutoInsertStore.clear()
    }

    private func updateReturnKey() {
        guard activeDocumentIdentifier != nil else { return }
        let title: String
        switch textDocumentProxy.returnKeyType ?? .default {
        case .go: title = "go"
        case .google, .search, .yahoo: title = "search"
        case .join: title = "join"
        case .next: title = "next"
        case .route: title = "route"
        case .send: title = "send"
        case .done: title = "done"
        case .emergencyCall: title = "call"
        case .continue: title = "continue"
        default: title = "return"
        }
        // This runs on every state refresh; only touch the button on change.
        guard returnButton.title(for: .normal) != title else { return }
        returnButton.setTitle(title, for: .normal)
        returnButton.accessibilityLabel = title.capitalized
    }

    private func updateUI(force: Bool = false) {
        updateWaveform()
        updatePartialPreview()
        refreshOpenAppActivation()
        if isKeyboardVisible { startRefreshing() }
        let uiState = KeyboardUIState(
            pendingAction: pendingAction,
            isKeyboardRecording: viewModel.isKeyboardRecording,
            isTranscribing: viewModel.isTranscribing,
            isKeyboardReady: viewModel.isKeyboardReady,
            hasFullAccess: hasFullAccess,
            hasDocumentContext: activeDocumentIdentifier != nil,
            showsPaste: clipboardHasText,
            notice: actionNotice?.text,
            localPhase: localPhase,
            dictatesLocally: dictatesLocally
        )
        guard force || uiState != renderedUIState else { return }
        renderedUIState = uiState

        actionStack.arrangedSubviews.forEach { view in
            actionStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let hasDocumentContext = activeDocumentIdentifier != nil
        let canUseBridge = viewModel.isKeyboardReady && hasFullAccess
        let dictatesLocally = uiState.dictatesLocally
        let localPhase = uiState.localPhase
        let microphoneOff = hasFullAccess && !isAppSessionActive && pendingAction == nil && !dictatesLocally
        openAppController?.view.isHidden = !microphoneOff
        actionControl.isHidden = microphoneOff
        let needsDocument = hasFullAccess
            && (viewModel.isKeyboardReady || viewModel.isKeyboardRecording || (dictatesLocally && localPhase == .idle))
        let isBusy = pendingAction != nil || (viewModel.isTranscribing && hasFullAccess) || localPhase == .transcribing
        // A finger still holding the control must be able to let go of it.
        actionControl.isEnabled = pressStartedClipAt != nil
            || (!isBusy && (!needsDocument || hasDocumentContext) && !microphoneOff)
        returnButton.isEnabled = hasDocumentContext
        deleteButton.isEnabled = hasDocumentContext
        pasteButton.isEnabled = hasDocumentContext
        setPasteKeyShown(uiState.showsPaste)
        let helperText = actionNotice?.text ?? defaultHelperText(canUseBridge: canUseBridge, pendingAction: pendingAction)
        helperLabel.text = actionNotice?.text
        helperLabel.isHidden = actionNotice?.text.isEmpty != false
        // Reserve explanation space only when it is actually needed. Normal
        // recording stays compact, with the waveform near the keyboard center.
        let showsNotice = !helperLabel.isHidden
        helperHeightConstraint?.constant = showsNotice ? 32 : 0
        keyboardHeightConstraint?.constant = keyboardHeight + (showsNotice ? 36 : 0)

        actionControl.accessibilityHint = helperText
        if !hasFullAccess {
            setStatusAction(systemName: "gearshape", title: "Enable Access", accessibilityLabel: "Show Full Access instructions", tintColor: palette.inkSoft)
        } else if pendingAction == .startingClip || localPhase == .starting {
            setStatusAction(systemName: "mic.fill", title: "Starting", accessibilityLabel: "Starting recording", tintColor: palette.live)
        } else if pendingAction == .stoppingClip || localPhase == .transcribing {
            // The moment the user taps Stop we leave the recording look behind and
            // show the processing state, even before the app confirms. Long clips
            // can take a while to transcribe, so the user must never be left
            // staring at the "recording" wave wondering if it is still capturing.
            setStatusAction(systemName: "waveform", title: "Transcribing", accessibilityLabel: "Transcribing", tintColor: palette.live)
        } else if viewModel.isKeyboardRecording || localPhase == .recording {
            setStatusAction(title: "", accessibilityLabel: "Tap to finish recording", tintColor: palette.live, showsWave: true)
        } else if viewModel.isTranscribing {
            setStatusAction(systemName: "waveform", title: "Transcribing", accessibilityLabel: "Transcribing", tintColor: palette.live)
        } else {
            actionControl.backgroundColor = palette.ink
            actionControl.layer.borderWidth = 0
            micImageView.image = UIImage(systemName: "mic.fill")
            micImageView.tintColor = palette.keySurface
            actionTitleLabel.text = ""
            actionTitleLabel.textColor = palette.keySurface
            actionStack.addArrangedSubview(micImageView)

            if !hasFullAccess {
                actionControl.accessibilityLabel = "Enable Full Access for VoiceType Keyboard"
            } else if viewModel.isKeyboardReady || dictatesLocally {
                actionControl.accessibilityLabel = "Tap to speak"
            } else {
                actionControl.accessibilityLabel = "Microphone off"
            }
        }
    }

    /// A preview only. The keyboard inserts nothing until the app publishes the
    /// final, corrected text as `latest`, and the app clears this text first.
    private func updatePartialPreview() {
        let text: String
        if localPhase != .idle {
            text = localDictation?.partialText ?? ""
        } else {
            text = hasFullAccess && (viewModel.isKeyboardRecording || viewModel.isTranscribing)
                ? viewModel.partialTranscript : ""
        }
        guard (promptLabel.text ?? "") != text else { return }
        promptLabel.text = text
        promptLabel.accessibilityValue = text
        promptLabel.isHidden = text.isEmpty
    }

    private func setStatusAction(
        systemName: String? = nil,
        title: String,
        accessibilityLabel: String,
        tintColor: UIColor,
        showsWave: Bool = false
    ) {
        actionControl.backgroundColor = palette.keySurface
        actionControl.layer.borderColor = tintColor.withAlphaComponent(0.22).cgColor
        actionControl.layer.borderWidth = 1
        actionControl.accessibilityLabel = accessibilityLabel
        if showsWave {
            actionStack.addArrangedSubview(waveformView)
            updateWaveformBorderGlow()
        } else if let systemName {
            micImageView.image = UIImage(systemName: systemName)
            micImageView.tintColor = tintColor
            actionStack.addArrangedSubview(micImageView)
        }
        actionTitleLabel.text = title
        actionTitleLabel.textColor = tintColor
        if !title.isEmpty {
            actionStack.addArrangedSubview(actionTitleLabel)
        }
    }

    private func defaultHelperText(canUseBridge: Bool, pendingAction: PendingKeyboardAction?) -> String {
        if pendingAction == .startingClip || localPhase == .starting {
            return "Starting clip..."
        }
        if pendingAction == .stoppingClip || localPhase == .transcribing {
            return "Processing audio..."
        }
        if !hasFullAccess {
            return "Enable Full Access in Settings."
        }
        if activeDocumentIdentifier == nil {
            return "Tap a text field to use VoiceType."
        }
        if viewModel.isKeyboardRecording || localPhase == .recording {
            return "Recording. Tap to finish."
        }
        if viewModel.isTranscribing {
            return "Processing audio..."
        }
        if canUseBridge {
            return ""
        }
        if dictatesLocally {
            return "Tap to speak, or hold and let go when you're done."
        }
        return "Open VoiceType from your Home Screen and tap Turn on keyboard mic."
    }

    // MARK: Press and hold, or tap

    /// Pressing starts a clip straight away, so holding the control and
    /// letting go dictates in one gesture. A quick tap still toggles.
    @objc private func actionPressed() {
        pressStartedClipAt = nil
        stopsClipOnceStarted = false
        updateDocumentContext()
        viewModel.refresh()
        clearResolvedPendingAction()
        guard hasFullAccess, pendingAction == nil, localPhase == .idle,
              !viewModel.isKeyboardRecording, !viewModel.isTranscribing,
              viewModel.isKeyboardReady || dictatesLocally else { return }
        noticeClearTask?.cancel()
        actionNotice = nil
        if startClip() { pressStartedClipAt = ProcessInfo.processInfo.systemUptime }
        updateUI()
    }

    @objc private func actionReleasedInside() {
        actionReleased(inside: true)
    }

    @objc private func actionReleasedOutside() {
        actionReleased(inside: false)
    }

    private func actionReleased(inside: Bool) {
        guard let startedAt = pressStartedClipAt else {
            // No press began a clip: a tap that stops one, an accessibility
            // activation, or a state where there is nothing to start.
            if inside { actionTapped() }
            return
        }
        pressStartedClipAt = nil
        if ProcessInfo.processInfo.systemUptime - startedAt >= holdToTalkThreshold {
            stopClip()
        }
        updateUI(force: true)
    }

    /// The app confirms a start a moment after it is asked. A user who has
    /// already let go by then gets the stop they asked for.
    private func stopClipHeldThroughStart() {
        guard stopsClipOnceStarted else { return }
        if viewModel.isKeyboardRecording, pendingAction == nil {
            stopsClipOnceStarted = false
            stopClip()
        } else if pendingAction != .startingClip {
            stopsClipOnceStarted = false
        }
    }

    @discardableResult
    private func startClip() -> Bool {
        if viewModel.isKeyboardReady {
            guard armAutoInsert() else { return false }
            setPendingAction(.startingClip)
            RecordingBridgeStore.requestStartClip()
            return true
        }
        guard dictatesLocally, localPhase == .idle, let identifier = activeDocumentIdentifier,
              localDictation?.start() == true else { return false }
        localInsertionDocumentIdentifier = identifier
        return true
    }

    private func stopClip() {
        if localPhase == .starting || localPhase == .recording {
            // The text follows the field where the user finished the clip.
            updateDocumentContext()
            localInsertionDocumentIdentifier = activeDocumentIdentifier
            localDictation?.finish()
        } else if pendingAction == .startingClip {
            stopsClipOnceStarted = true
        } else if viewModel.isKeyboardRecording, pendingAction == nil {
            guard armAutoInsert() else { return }
            setPendingAction(.stoppingClip)
            updateUI(force: true)
            // Re-arm here: the armed state is cleared whenever the keyboard
            // disappears, so the transcript follows the field where the user
            // actually finished the clip.
            RecordingBridgeStore.requestStopClip()
        }
    }

    private func finishLocalClip(_ outcome: KeyboardLocalDictation.Outcome) {
        let target = localInsertionDocumentIdentifier
        localInsertionDocumentIdentifier = nil
        pressStartedClipAt = nil
        switch outcome {
        case let .transcript(text):
            // Only into the field the clip was finished in. Anywhere else the
            // text is in History, where the user can copy it.
            if let target, let identifier = visibleDocumentIdentifier(),
               identifier == target, identifier == activeDocumentIdentifier {
                textDocumentProxy.insertText(text)
            }
        case .discarded:
            break
        case .noSpeech:
            showNotice("No speech detected — nothing charged", for: 4)
        case let .failed(message):
            showNotice(message, for: 4)
        case .captureUnavailable:
            // The main control turns back into the link that opens the app.
            showNotice("Couldn't record here. Tap the mic to open VoiceType.", for: 4)
        }
        refreshKeyboardState()
    }

    @objc private func actionTapped() {
        updateDocumentContext()
        viewModel.refresh()
        clearResolvedPendingAction()
        guard pendingAction == nil, !viewModel.isTranscribing || !hasFullAccess,
              localPhase != .transcribing || !hasFullAccess else {
            updateUI()
            return
        }
        actionNotice = nil

        if !hasFullAccess {
            clearAutoInsert()
            actionNotice = .status("Settings → General → Keyboard → Keyboards → VoiceType → Allow Full Access.")
        } else if viewModel.isKeyboardRecording || localPhase == .starting || localPhase == .recording {
            stopClip()
        } else if viewModel.isKeyboardReady || dictatesLocally {
            guard startClip() else { updateUI(); return }
        } else {
            setPendingAction(nil)
        }
        viewModel.refresh()
        clearResolvedPendingAction()
        updateUI()
    }

    @objc private func pasteTapped() {
        updateDocumentContext()
        guard activeDocumentIdentifier != nil else { updateUI(); return }
        guard hasFullAccess else {
            showNotice("Allow Full Access to paste from VoiceType Keyboard.")
            return
        }
        // Read the clipboard only for this explicit tap. Keyboards have no
        // paste command on the text proxy, so the text is inserted directly.
        guard pasteboard.hasStrings, let text = pasteboard.string, !text.isEmpty else {
            showNotice("The clipboard has no text to paste.")
            return
        }
        textDocumentProxy.insertText(text)
    }

    /// The Paste key takes its place in the bottom row only while there is
    /// text to paste; the other keys close up when it leaves.
    private func setPasteKeyShown(_ shown: Bool) {
        guard pasteButton.isHidden == shown else { return }
        let change = {
            self.pasteButton.isHidden = !shown
            self.pasteButton.alpha = shown ? 1 : 0
            self.bottomRow.layoutIfNeeded()
        }
        if isKeyboardVisible, view.window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: change)
        } else {
            UIView.performWithoutAnimation(change)
        }
    }

    private func showNotice(_ text: String, for duration: TimeInterval = 2.5) {
        noticeClearTask?.cancel()
        actionNotice = .timed(text)
        updateUI()
        UIAccessibility.post(notification: .announcement, argument: text)
        noticeClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self, self.actionNotice == .timed(text) else { return }
            self.actionNotice = nil
            self.updateUI()
        }
    }

    /// State changes clear only the status notices that describe them. A
    /// timed notice stays until its own timer ends.
    private func clearStatusNotice() {
        if case .status = actionNotice { actionNotice = nil }
    }

    /// Without this, a clip that produced no text would just return the
    /// keyboard to ready. Each notice shows once, and only while visible.
    private func showUnseenFailureNotice() {
        guard hasFullAccess, isKeyboardVisible, viewIfLoaded?.window != nil,
              let notice = KeyboardFailureNoticeStore.claimUnshown() else { return }
        showNotice(notice.message, for: 4)
    }

    @objc private func returnTapped() {
        updateDocumentContext()
        guard activeDocumentIdentifier != nil else { updateUI(); return }
        textDocumentProxy.insertText("\n")
    }

    @objc private func deleteTapped() {
        updateDocumentContext()
        guard activeDocumentIdentifier != nil else { updateUI(); return }
        textDocumentProxy.deleteBackward()
    }

    @objc private func deleteLongPressed(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            updateDocumentContext()
            guard activeDocumentIdentifier != nil else { updateUI(); return }
            playKeyFeedback(intensity: 0.9)
            setPressed(true, for: deleteButton)
            textDocumentProxy.deleteBackward()
            startDeleteRepeat()
        case .ended, .cancelled, .failed:
            stopDeleteRepeat()
            setPressed(false, for: deleteButton)
        case .changed:
            let isInside = deleteButton.bounds.contains(recognizer.location(in: deleteButton))
            if !isInside {
                stopDeleteRepeat()
            } else if deleteRepeatTimer == nil {
                startDeleteRepeat()
            }
            setPressed(isInside, for: deleteButton)
        default:
            break
        }
    }

    private func startDeleteRepeat() {
        stopDeleteRepeat()
        guard let identifier = visibleDocumentIdentifier(), identifier == activeDocumentIdentifier else { return }
        deleteRepeatDocumentIdentifier = identifier
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.deleteRepeatTick() }
        }
        deleteRepeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func deleteRepeatTick() {
        guard deleteRepeatTimer != nil, let deleteRepeatDocumentIdentifier,
              let identifier = visibleDocumentIdentifier(),
              deleteRepeatDocumentIdentifier == identifier, activeDocumentIdentifier == identifier else {
            stopDeleteRepeat()
            return
        }
        textDocumentProxy.deleteBackward()
        playKeyFeedback(intensity: 0.45)
    }

    private func stopDeleteRepeat() {
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = nil
        deleteRepeatDocumentIdentifier = nil
    }

    private func setPendingAction(_ action: PendingKeyboardAction?) {
        pendingAction = action
        pendingActionStartedAt = action == nil ? nil : Date()
    }

    private func clearResolvedPendingAction() {
        guard let pendingAction else {
            if viewModel.isKeyboardRecording || viewModel.isTranscribing {
                clearStatusNotice()
            }
            return
        }

        switch pendingAction {
        case .startingClip where viewModel.isKeyboardRecording:
            setPendingAction(nil)
            clearStatusNotice()
        case .stoppingClip where !viewModel.isKeyboardRecording:
            setPendingAction(nil)
            clearStatusNotice()
        default:
            guard
                let pendingActionStartedAt,
                Date().timeIntervalSince(pendingActionStartedAt) >= pendingActionTimeout
            else {
                return
            }
            setPendingAction(nil)
            clearAutoInsert()
            actionNotice = .status(pendingAction.timeoutMessage)
        }
    }
}

private struct KeyboardOpenAppLink: View {
    private let palette = KeyboardPalette()
    let destination: URL
    let onPress: @MainActor () -> Void

    var body: some View {
        Link(destination: destination) {
            Image(systemName: "mic")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(Color(uiColor: palette.keySurface))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: palette.ink), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(KeyboardLinkButtonStyle(onPress: onPress))
        .accessibilityLabel("Turn on keyboard microphone")
        .accessibilityHint("Opens VoiceType and enables the background microphone. Return here to dictate.")
        .accessibilityIdentifier("keyboard.openAppLink")
    }
}

private struct KeyboardLinkButtonStyle: ButtonStyle {
    let onPress: @MainActor () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.82 : 1)
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { onPress() }
            }
    }
}

private struct KeyboardUIState: Equatable {
    let pendingAction: PendingKeyboardAction?
    let isKeyboardRecording: Bool
    let isTranscribing: Bool
    let isKeyboardReady: Bool
    let hasFullAccess: Bool
    let hasDocumentContext: Bool
    let showsPaste: Bool
    let notice: String?
    let localPhase: KeyboardLocalDictation.Phase
    let dictatesLocally: Bool
}

/// A status notice explains the keyboard's state and clears when that state
/// resolves. A timed notice, from `showNotice`, clears on its own timer, a
/// newer notice or the user's next tap of the main control.
private enum KeyboardNotice: Equatable {
    case status(String)
    case timed(String)

    var text: String {
        switch self {
        case let .status(text), let .timed(text): text
        }
    }
}

private enum PendingKeyboardAction {
    case startingClip
    case stoppingClip

    var timeoutMessage: String {
        switch self {
        case .startingClip:
            return "VoiceType did not respond. Reopen it and try again."
        case .stoppingClip:
            return "Clip did not finish. Reopen VoiceType to check it."
        }
    }
}

private final class KeyboardActionControl: UIControl {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard
            isEnabled,
            !isHidden,
            alpha >= 0.01,
            self.point(inside: point, with: event)
        else {
            return nil
        }
        return self
    }
}

@MainActor
final class KeyboardViewModel: ObservableObject {
    @Published private(set) var snapshot = SharedTranscriptStore.latest
    @Published private(set) var recordingState = RecordingBridgeStore.state
    /// Words heard so far in this session's clip, while it is recorded live
    /// or transcribed.
    @Published private(set) var partialTranscript = ""

    var isRecording: Bool {
        recordingState.isRecording
    }

    var isKeyboardReady: Bool {
        recordingState.mode == .keyboardReady
    }

    var isKeyboardRecording: Bool {
        recordingState.mode == .keyboardRecording
    }

    var isTranscribing: Bool {
        recordingState.mode == .transcribing
    }

    func refresh() {
        snapshot = SharedTranscriptStore.latest
        recordingState = RecordingBridgeStore.state
        partialTranscript = isKeyboardRecording || isTranscribing
            ? PartialTranscriptStore.latest(for: recordingState.sessionID)?.text ?? "" : ""
    }
}

private struct KeyboardPalette {
    let keySurface = UIColor.voiceType(light: .white,
                                       dark: UIColor(red: 0.173, green: 0.173, blue: 0.184, alpha: 1))
    let keyGray = UIColor.voiceType(light: UIColor(red: 0.714, green: 0.741, blue: 0.788, alpha: 1),
                                    dark: UIColor(red: 0.231, green: 0.231, blue: 0.242, alpha: 1))
    let ink = UIColor.voiceType(light: UIColor(red: 0.102, green: 0.110, blue: 0.122, alpha: 1),
                                dark: UIColor(red: 0.945, green: 0.949, blue: 0.957, alpha: 1))
    let disabledInk = UIColor.voiceType(light: UIColor(red: 0.102, green: 0.110, blue: 0.122, alpha: 0.48),
                                        dark: UIColor(red: 0.945, green: 0.949, blue: 0.957, alpha: 0.38))
    let inkSoft = UIColor.voiceType(light: UIColor(red: 0.243, green: 0.263, blue: 0.294, alpha: 1),
                                    dark: UIColor(red: 0.760, green: 0.768, blue: 0.792, alpha: 1))
    let muted = UIColor.voiceType(light: UIColor(red: 0.408, green: 0.439, blue: 0.486, alpha: 1),
                                  dark: UIColor(red: 0.596, green: 0.608, blue: 0.639, alpha: 1))
    let accent = UIColor.voiceType(light: UIColor(red: 0.878, green: 0.631, blue: 0.102, alpha: 1),
                                   dark: UIColor(red: 0.941, green: 0.737, blue: 0.271, alpha: 1))
    let live = UIColor.voiceType(light: UIColor(red: 0.812, green: 0.290, blue: 0.125, alpha: 1),
                                 dark: UIColor(red: 0.980, green: 0.480, blue: 0.260, alpha: 1))
}

private extension UIColor {
    static func voiceType(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traitCollection in
            traitCollection.userInterfaceStyle == .dark ? dark : light
        }
    }
}

private final class KeyboardMarkView: UIView {
    private let palette = KeyboardPalette()
    private let heights: [CGFloat] = [10, 18, 24, 16, 8]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
    }

    override func draw(_ rect: CGRect) {
        let bars = heights + [24]
        let barWidth: CGFloat = 2.4
        let spacing: CGFloat = 3
        let totalWidth = CGFloat(bars.count) * barWidth + CGFloat(bars.count - 1) * spacing
        var x = (bounds.width - totalWidth) / 2
        for (index, height) in bars.enumerated() {
            let y = (bounds.height - height) / 2
            let path = UIBezierPath(roundedRect: CGRect(x: x, y: y, width: barWidth, height: height), cornerRadius: barWidth / 2)
            (index == bars.count - 1 ? palette.accent : palette.ink).setFill()
            path.fill()
            x += barWidth + spacing
        }
    }
}

@MainActor
private final class WaveformDisplayLinkProxy: NSObject {
    weak var target: KeyboardViewController?

    init(target: KeyboardViewController) {
        self.target = target
    }

    @objc func handleTick(_ link: CADisplayLink) {
        if let target {
            target.handleWaveformDisplayLink(link)
        } else {
            link.invalidate()
        }
    }
}

@MainActor
final class KeyboardAudioWaveformView: UIView {
    static let barCount = 21
    static let barWidth: CGFloat = 3
    static let barSpacing: CGFloat = 4
    static let minimumBarHeight: CGFloat = 3
    static let maximumBarHeight: CGFloat = 32
    static let viewHeight: CGFloat = 34
    static let totalWidth: CGFloat = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing

    private static let heightRange: CGFloat = maximumBarHeight - minimumBarHeight
    private static let historyCapacity = 16
    private static let historyStep: TimeInterval = 1.0 / 60.0

    var barColor: UIColor = .systemOrange {
        didSet { refreshColors() }
    }

    private(set) var currentEnvelope: CGFloat = 0
    private var peakEnvelope: CGFloat = 0
    private var targetLevel: CGFloat = 0
    private var targetPeak: CGFloat = 0
    private var energyHistory = Array(repeating: CGFloat.zero, count: historyCapacity)
    private var historyAccumulator: TimeInterval = 0
    private var speechPhase: CGFloat = 0
    private var barLevels = Array(repeating: CGFloat.zero, count: barCount)
    private var barLayers: [CALayer] = []
    private let distances: [CGFloat]
    private let bellWeights: [CGFloat]
    private let edgeOpacities: [CGFloat]
    private let centerFocus: [CGFloat]
    private var styleTraitRegistration: UITraitChangeRegistration?

    var renderedBarHeights: [CGFloat] {
        barLayers.map(\.bounds.height)
    }

    var renderedBarOpacities: [Float] {
        barLayers.map(\.opacity)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.totalWidth, height: Self.viewHeight)
    }

    override init(frame: CGRect) {
        let center = CGFloat(Self.barCount - 1) / 2
        var distances: [CGFloat] = []
        var bellWeights: [CGFloat] = []
        var edgeOpacities: [CGFloat] = []
        var centerFocus: [CGFloat] = []
        distances.reserveCapacity(Self.barCount)
        bellWeights.reserveCapacity(Self.barCount)
        edgeOpacities.reserveCapacity(Self.barCount)
        centerFocus.reserveCapacity(Self.barCount)

        for index in 0..<Self.barCount {
            let d = abs(CGFloat(index) - center) / center
            distances.append(d)
            bellWeights.append(0.22 + 0.78 * pow(cos(d * .pi * 0.5), 1.4))
            edgeOpacities.append(0.45 + 0.55 * cos(d * .pi * 0.5))
            centerFocus.append(pow(1 - d, 2))
        }
        self.distances = distances
        self.bellWeights = bellWeights
        self.edgeOpacities = edgeOpacities
        self.centerFocus = centerFocus

        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        accessibilityIdentifier = "keyboard.audioWaveform"

        for _ in 0..<Self.barCount {
            let barLayer = CALayer()
            barLayer.cornerCurve = .continuous
            barLayer.cornerRadius = Self.barWidth / 2
            barLayer.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.minimumBarHeight)
            layer.addSublayer(barLayer)
            barLayers.append(barLayer)
        }

        styleTraitRegistration = registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (view: KeyboardAudioWaveformView, _: UITraitCollection) in
            view.refreshColors()
        }
        refreshColors()
        applyBarLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let scale = window?.screen.scale ?? traitCollection.displayScale
        guard scale > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for barLayer in barLayers {
            barLayer.contentsScale = scale
        }
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let startX = (bounds.width - Self.totalWidth) * 0.5 + Self.barWidth * 0.5
        let stride = Self.barWidth + Self.barSpacing
        let midY = bounds.midY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, barLayer) in barLayers.enumerated() {
            barLayer.position = CGPoint(x: startX + CGFloat(index) * stride, y: midY)
        }
        CATransaction.commit()
    }

    func refreshColors() {
        let resolved = barColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for barLayer in barLayers {
            barLayer.backgroundColor = resolved
        }
        CATransaction.commit()
    }

    func ingestSample(level: CGFloat, peak: CGFloat, reduceMotion: Bool, immediate: Bool) {
        let clampedLevel = level.isFinite ? min(1, max(0, level)) : 0
        let clampedPeak = peak.isFinite ? max(clampedLevel, min(1, max(0, peak))) : clampedLevel
        targetLevel = clampedLevel
        targetPeak = clampedPeak

        guard immediate else { return }
        if clampedLevel == 0 && clampedPeak == 0 {
            reset()
            return
        }

        let instantEnergy = clampedLevel * 0.65 + clampedPeak * 0.35
        currentEnvelope = clampedLevel
        peakEnvelope = clampedPeak

        if reduceMotion {
            for index in 0..<Self.barCount {
                barLevels[index] = min(1, max(0, instantEnergy * bellWeights[index]))
            }
        } else {
            pushHistory(instantEnergy)
            let transient = max(0, clampedPeak - clampedLevel)
            for index in 0..<Self.barCount {
                let d = distances[index]
                let delayed = sampleHistory(lagFrames: d * 8.0, instant: instantEnergy)
                let instantWeight = max(0.15, 1.0 - 0.85 * pow(d, 0.85))
                let rawEnergy = instantEnergy * instantWeight + delayed * (1 - instantWeight)
                let punched = rawEnergy + transient * 0.26 * centerFocus[index]
                barLevels[index] = min(1, max(0, punched * bellWeights[index]))
            }
        }
        applyBarLayers()
    }

    func step(dt rawDT: TimeInterval) {
        let dt = min(1.0 / 20.0, max(1.0 / 240.0, rawDT.isFinite ? rawDT : 1.0 / 60.0))

        // Fast attack for instant vocal onset; smooth, gentle release when pausing.
        let envelopeTau = targetLevel > currentEnvelope ? 0.020 : 0.115
        let envelopeAlpha = CGFloat(1 - exp(-dt / envelopeTau))
        currentEnvelope += (targetLevel - currentEnvelope) * envelopeAlpha

        let peakTau = targetPeak > peakEnvelope ? 0.012 : 0.078
        let peakAlpha = CGFloat(1 - exp(-dt / peakTau))
        peakEnvelope += (targetPeak - peakEnvelope) * peakAlpha

        let instantEnergy = currentEnvelope * 0.65 + peakEnvelope * 0.35
        historyAccumulator += dt
        while historyAccumulator >= Self.historyStep {
            historyAccumulator -= Self.historyStep
            pushHistory(instantEnergy)
        }

        // Phase advances strictly proportionally to measured voice energy and
        // freezes cleanly during silence — never producing idle fake motion.
        if currentEnvelope > 0.008 {
            let phaseStep = CGFloat(dt) * (5.2 + 7.8 * currentEnvelope)
            speechPhase = (speechPhase + phaseStep).truncatingRemainder(dividingBy: .pi * 2)
        }

        let transient = max(0, peakEnvelope - currentEnvelope)
        var maxBar: CGFloat = 0
        for index in 0..<Self.barCount {
            let d = distances[index]
            let delayed = sampleHistory(lagFrames: d * 8.0, instant: instantEnergy)
            let instantWeight = max(0.15, 1.0 - 0.85 * pow(d, 0.85))
            let rawEnergy = instantEnergy * instantWeight + delayed * (1 - instantWeight)
            let punched = rawEnergy + transient * 0.26 * centerFocus[index]
            let waveMod = 0.18 * sin(d * 5.8 - speechPhase) + 0.08 * cos(d * 10.5 - speechPhase * 1.6)
            let contour = 1.0 + waveMod * min(1, rawEnergy * 2.2)
            let barTarget = min(1, max(0, punched * bellWeights[index] * contour))

            let barTau = barTarget > barLevels[index] ? 0.020 : (0.105 + 0.045 * d)
            let barAlpha = CGFloat(1 - exp(-dt / barTau))
            let next = barLevels[index] + (barTarget - barLevels[index]) * barAlpha
            barLevels[index] = next
            if next > maxBar { maxBar = next }
        }

        if targetLevel == 0 && targetPeak == 0 && currentEnvelope < 0.004 && peakEnvelope < 0.004 {
            currentEnvelope = 0
            peakEnvelope = 0
            if maxBar < 0.004 {
                for index in 0..<Self.barCount { barLevels[index] = 0 }
                for index in 0..<Self.historyCapacity { energyHistory[index] = 0 }
                historyAccumulator = 0
            }
        }

        applyBarLayers()
    }

    func reset() {
        targetLevel = 0
        targetPeak = 0
        currentEnvelope = 0
        peakEnvelope = 0
        historyAccumulator = 0
        speechPhase = 0
        var hadNonZero = false
        for index in 0..<Self.barCount where barLevels[index] != 0 {
            barLevels[index] = 0
            hadNonZero = true
        }
        for index in 0..<Self.historyCapacity {
            energyHistory[index] = 0
        }
        if hadNonZero {
            applyBarLayers()
        }
    }

    private func pushHistory(_ value: CGFloat) {
        for index in stride(from: Self.historyCapacity - 1, through: 1, by: -1) {
            energyHistory[index] = energyHistory[index - 1]
        }
        energyHistory[0] = value
    }

    private func sampleHistory(lagFrames: CGFloat, instant: CGFloat) -> CGFloat {
        guard lagFrames > 0 else { return instant }
        let maxLag = CGFloat(Self.historyCapacity)
        let clampedLag = min(maxLag, lagFrames)
        let lowerIndex = Int(floor(clampedLag))
        let fraction = clampedLag - CGFloat(lowerIndex)
        let lowerValue = lowerIndex == 0 ? instant : energyHistory[lowerIndex - 1]
        let upperIndex = min(Self.historyCapacity, lowerIndex + 1)
        let upperValue = upperIndex == 0 ? instant : energyHistory[upperIndex - 1]
        return lowerValue + (upperValue - lowerValue) * fraction
    }

    private func applyBarLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for index in 0..<Self.barCount {
            let level = barLevels[index]
            let height = Self.minimumBarHeight + Self.heightRange * level
            barLayers[index].bounds.size = CGSize(width: Self.barWidth, height: height)
            let activity = 0.55 + 0.45 * min(1, level * 1.4)
            barLayers[index].opacity = Float(edgeOpacities[index] * activity)
        }
        CATransaction.commit()
    }
}
