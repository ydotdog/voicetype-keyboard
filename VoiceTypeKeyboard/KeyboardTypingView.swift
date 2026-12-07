import UIKit

/// The keys shown while Full Access is off.
///
/// Dictation needs Full Access: without it iOS gives a keyboard neither the
/// microphone nor the network. Until the user allows it, VoiceType is an
/// ordinary typing keyboard (letters, numbers, punctuation, space, delete and
/// return), so it is useful in either state, as App Review guideline 4.4.1
/// asks of every keyboard.
final class KeyboardTypingView: UIView {
    enum Page: Equatable { case letters, numbers, symbols }

    static let preferredHeight: CGFloat = 254
    static let fullAccessPrompt = "Allow Full Access to dictate"
    static let fullAccessPath = "Settings → Apps → VoiceType → Keyboards → Allow Full Access"

    /// The controller owns the text field: each of these checks that a field
    /// is still focused before touching it.
    var insertText: (String) -> Void = { _ in }
    var deleteBackward: () -> Void = {}
    var insertReturn: () -> Void = {}
    var keyFeedback: () -> Void = {}

    /// The controller attaches the system's input-mode action to this key.
    let nextKeyboardButton = UIButton(type: .custom)
    let bannerButton = UIButton(type: .system)

    private(set) var page: Page = .letters
    private(set) var isShifted = false
    private(set) var showsFullAccessPath = false

    private let palette = KeyboardPalette()
    private let rows = UIStackView()
    private var letterKeys: [UIButton] = []
    private var shiftButton: UIButton?
    private var deleteTimer: Timer?

    private static let letterRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
    private static let numberRows = ["1234567890", "-/:;()$&@\"", ".,?!'"]
    private static let symbolRows = ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"]

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - State

    /// Capitalizes the start of a sentence, as the system keyboard does.
    /// `contextBefore` is the text before the cursor.
    func updateAutomaticShift(contextBefore: String?, capitalizesSentences: Bool) {
        guard page == .letters else { return }
        setShifted(capitalizesSentences && Self.startsSentence(after: contextBefore))
    }

    static func startsSentence(after context: String?) -> Bool {
        guard let context, !context.isEmpty else { return true }
        guard let last = context.last, last.isWhitespace else { return false }
        if last.isNewline { return true }
        guard let previous = context.reversed().first(where: { !$0.isWhitespace }) else { return true }
        return ".!?".contains(previous)
    }

    /// Back to the first page and the short prompt, for the next time the
    /// keys are shown.
    func reset() {
        stopDeleteRepeat()
        showsFullAccessPath = false
        updateBanner()
        if page != .letters { show(.letters) }
    }

    private func setShifted(_ shifted: Bool) {
        guard shifted != isShifted else { return }
        isShifted = shifted
        updateLetterCase()
    }

    private func show(_ newPage: Page) {
        page = newPage
        if newPage != .letters { isShifted = false }
        rebuildRows()
    }

    // MARK: - Layout

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "keyboard.typing"

        bannerButton.translatesAutoresizingMaskIntoConstraints = false
        bannerButton.accessibilityIdentifier = "keyboard.fullAccessBanner"
        // Activated once on the persistent globe button so switching pages
        // does not accumulate duplicate width constraints.
        let globeWidth = nextKeyboardButton.widthAnchor.constraint(equalToConstant: 44)
        globeWidth.priority = UILayoutPriority(999)
        globeWidth.isActive = true
        bannerButton.accessibilityHint = Self.fullAccessPath
        bannerButton.titleLabel?.numberOfLines = 2
        bannerButton.titleLabel?.textAlignment = .center
        bannerButton.titleLabel?.adjustsFontSizeToFitWidth = true
        bannerButton.titleLabel?.minimumScaleFactor = 0.8
        bannerButton.tintColor = palette.inkSoft
        bannerButton.addTarget(self, action: #selector(bannerTapped), for: .touchUpInside)
        addSubview(bannerButton)

        rows.axis = .vertical
        rows.spacing = 10
        rows.distribution = .fillEqually
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)

        NSLayoutConstraint.activate([
            bannerButton.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            bannerButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bannerButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bannerButton.heightAnchor.constraint(equalToConstant: 36),

            rows.topAnchor.constraint(equalTo: bannerButton.bottomAnchor, constant: 4),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])

        configureKey(nextKeyboardButton, title: nil, systemName: "globe", identifier: "keyboard.typing.nextKeyboard",
                     label: "Next keyboard", isCharacter: false)
        updateBanner()
        rebuildRows()
    }

    private func updateBanner() {
        let text = showsFullAccessPath ? Self.fullAccessPath : Self.fullAccessPrompt
        var title = AttributedString(text)
        title.font = .systemFont(ofSize: showsFullAccessPath ? 12 : 14, weight: .medium)
        var configuration = UIButton.Configuration.plain()
        configuration.attributedTitle = title
        configuration.image = showsFullAccessPath ? nil : UIImage(
            systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        configuration.imagePadding = 6
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8)
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.titleAlignment = .center
        bannerButton.configuration = configuration
        bannerButton.accessibilityLabel = text
    }

    private func rebuildRows() {
        stopDeleteRepeat()
        rows.arrangedSubviews.forEach { view in
            rows.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        letterKeys = []
        shiftButton = nil

        let source: [String]
        switch page {
        case .letters: source = Self.letterRows
        case .numbers: source = Self.numberRows
        case .symbols: source = Self.symbolRows
        }

        rows.addArrangedSubview(characterRow(source[0]))

        // The middle letter row is one key short and sits inset, as on the
        // system keyboard.
        let middle = characterRow(source[1])
        if page == .letters {
            let container = UIView()
            middle.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(middle)
            NSLayoutConstraint.activate([
                middle.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                middle.widthAnchor.constraint(equalTo: container.widthAnchor, multiplier: 0.9),
                middle.topAnchor.constraint(equalTo: container.topAnchor),
                middle.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            rows.addArrangedSubview(container)
        } else {
            rows.addArrangedSubview(middle)
        }

        rows.addArrangedSubview(thirdRow(source[2]))
        rows.addArrangedSubview(bottomRow())
        updateLetterCase()
    }

    private func characterRow(_ characters: String) -> UIStackView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 6
        row.distribution = .fillEqually
        for character in characters {
            let text = String(character)
            let key = UIButton(type: .custom)
            configureKey(key, title: text, systemName: nil, identifier: "keyboard.key.\(text)", label: text, isCharacter: true)
            key.addTarget(self, action: #selector(characterTapped(_:)), for: .touchUpInside)
            if page == .letters { letterKeys.append(key) }
            row.addArrangedSubview(key)
        }
        return row
    }

    private func thirdRow(_ characters: String) -> UIStackView {
        let leading = UIButton(type: .custom)
        switch page {
        case .letters:
            configureKey(leading, title: nil, systemName: "shift", identifier: "keyboard.shift", label: "Shift", isCharacter: false)
            leading.addTarget(self, action: #selector(shiftTapped), for: .touchUpInside)
            shiftButton = leading
        case .numbers:
            configureKey(leading, title: "#+=", systemName: nil, identifier: "keyboard.symbols", label: "Symbols", isCharacter: false)
            leading.addTarget(self, action: #selector(symbolsTapped), for: .touchUpInside)
        case .symbols:
            configureKey(leading, title: "123", systemName: nil, identifier: "keyboard.numbers", label: "Numbers", isCharacter: false)
            leading.addTarget(self, action: #selector(numbersTapped), for: .touchUpInside)
        }

        let delete = UIButton(type: .custom)
        configureKey(delete, title: nil, systemName: "delete.left", identifier: "keyboard.typing.delete", label: "Delete", isCharacter: false)
        delete.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(deleteLongPressed(_:)))
        longPress.minimumPressDuration = 0.35
        delete.addGestureRecognizer(longPress)

        let characterKeys = characterRow(characters)
        let row = UIStackView(arrangedSubviews: [leading, characterKeys, delete])
        row.axis = .horizontal
        row.spacing = 12
        row.distribution = .fill
        NSLayoutConstraint.activate([
            leading.widthAnchor.constraint(equalTo: delete.widthAnchor),
            characterKeys.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.7, constant: -6)
        ])
        return row
    }

    private func bottomRow() -> UIStackView {
        let pageKey = UIButton(type: .custom)
        if page == .letters {
            configureKey(pageKey, title: "123", systemName: nil, identifier: "keyboard.numbers", label: "Numbers", isCharacter: false)
            pageKey.addTarget(self, action: #selector(numbersTapped), for: .touchUpInside)
        } else {
            configureKey(pageKey, title: "ABC", systemName: nil, identifier: "keyboard.letters", label: "Letters", isCharacter: false)
            pageKey.addTarget(self, action: #selector(lettersTapped), for: .touchUpInside)
        }

        let space = UIButton(type: .custom)
        configureKey(space, title: "space", systemName: nil, identifier: "keyboard.space", label: "Space", isCharacter: true)
        space.titleLabel?.font = .systemFont(ofSize: 16)
        space.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let returnKey = UIButton(type: .custom)
        configureKey(returnKey, title: "return", systemName: nil, identifier: "keyboard.typing.return", label: "Return", isCharacter: false)
        returnKey.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [pageKey, nextKeyboardButton, space, returnKey])
        row.axis = .horizontal
        row.spacing = 6
        row.distribution = .fill
        NSLayoutConstraint.activate([
            pageKey.widthAnchor.constraint(equalToConstant: 46),
            returnKey.widthAnchor.constraint(equalToConstant: 88)
        ])
        return row
    }

    private func configureKey(_ key: UIButton, title: String?, systemName: String?, identifier: String,
                              label: String, isCharacter: Bool) {
        key.backgroundColor = isCharacter ? palette.keySurface : palette.keyGray
        key.setTitleColor(palette.ink, for: .normal)
        key.tintColor = palette.ink
        key.titleLabel?.font = .systemFont(ofSize: isCharacter ? 22 : 16)
        key.setTitle(title, for: .normal)
        if let systemName {
            key.setImage(UIImage(systemName: systemName,
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        }
        key.layer.cornerRadius = 6
        key.layer.cornerCurve = .continuous
        key.layer.shadowColor = UIColor.black.cgColor
        key.layer.shadowOpacity = 0.28
        key.layer.shadowRadius = 0
        key.layer.shadowOffset = CGSize(width: 0, height: 1)
        key.accessibilityIdentifier = identifier
        key.accessibilityLabel = label
        key.accessibilityTraits = .keyboardKey
        // A key is added to a row more than once over its life only in the
        // case of the globe key; its targets are the same each time.
        key.removeTarget(self, action: #selector(keyDown(_:)), for: .allEvents)
        key.removeTarget(self, action: #selector(keyUp(_:)), for: .allEvents)
        key.addTarget(self, action: #selector(keyDown(_:)), for: [.touchDown, .touchDragEnter])
        key.addTarget(self, action: #selector(keyUp(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    private func updateLetterCase() {
        for key in letterKeys {
            guard let title = key.title(for: .normal) else { continue }
            let text = isShifted ? title.uppercased() : title.lowercased()
            key.setTitle(text, for: .normal)
            key.accessibilityLabel = text
        }
        guard let shiftButton else { return }
        shiftButton.setImage(UIImage(systemName: isShifted ? "shift.fill" : "shift",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        shiftButton.backgroundColor = isShifted ? palette.keySurface : palette.keyGray
        shiftButton.accessibilityValue = isShifted ? "On" : "Off"
    }

    // MARK: - Keys

    @objc private func keyDown(_ key: UIButton) {
        key.alpha = 0.55
        keyFeedback()
    }

    @objc private func keyUp(_ key: UIButton) {
        key.alpha = 1
    }

    @objc private func characterTapped(_ key: UIButton) {
        guard let text = key.title(for: .normal) else { return }
        insertText(text)
        if page == .letters { setShifted(false) }
    }

    @objc private func spaceTapped() {
        insertText(" ")
        if page != .letters { show(.letters) }
    }

    @objc private func returnTapped() {
        insertReturn()
        if page != .letters { show(.letters) }
    }

    @objc private func shiftTapped() { setShifted(!isShifted) }
    @objc private func numbersTapped() { show(.numbers) }
    @objc private func symbolsTapped() { show(.symbols) }
    @objc private func lettersTapped() { show(.letters) }

    @objc private func bannerTapped() {
        showsFullAccessPath.toggle()
        updateBanner()
    }

    @objc private func deleteTapped() { deleteBackward() }

    @objc private func deleteLongPressed(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            deleteBackward()
            stopDeleteRepeat()
            let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.deleteTimer != nil else { return }
                    self.deleteBackward()
                }
            }
            deleteTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        case .ended, .cancelled, .failed:
            stopDeleteRepeat()
            recognizer.view?.alpha = 1
        default:
            break
        }
    }

    private func stopDeleteRepeat() {
        deleteTimer?.invalidate()
        deleteTimer = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopDeleteRepeat() }
    }
}
