import SwiftUI

// MARK: - The stage

/// The deep green canvas that sign-in and setup play on. Its colours are
/// fixed: the stage looks the same in light and dark appearance.
enum Stage {
    static let top = Color(red: 0.165, green: 0.208, blue: 0.141)
    static let bottom = Color(red: 0.063, green: 0.086, blue: 0.055)
    static let cream = Color(red: 0.965, green: 0.945, blue: 0.898)
    static let creamSoft = cream.opacity(0.62)
    static let creamFaint = cream.opacity(0.14)
    static let amber = Color(red: 0.941, green: 0.737, blue: 0.271)
    static let inkOnCream = Color(red: 0.102, green: 0.137, blue: 0.086)
    static let live = Color(red: 0.980, green: 0.480, blue: 0.260)
}

struct StageBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Stage.top, Stage.bottom], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Stage.amber.opacity(0.17), .clear],
                           center: UnitPoint(x: 0.5, y: 0.2), startRadius: 0, endRadius: 360)
        }
        .ignoresSafeArea()
    }
}

struct StagePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Stage.inkOnCream)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(Stage.cream, in: Capsule())
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
            .sensoryFeedback(.impact(weight: .light), trigger: configuration.isPressed) { _, pressed in pressed }
    }
}

/// A quiet text button on the stage.
struct StageLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Stage.cream.opacity(configuration.isPressed ? 0.5 : 0.82))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

// MARK: - Motion

/// Every demo is drawn from a single number, the seconds since its loop
/// began. That keeps the choreography in one place and lets a test draw any
/// moment of it.
enum Motion {
    static func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

    /// 0 before `start`, 1 after `end`, eased in between.
    static func ramp(_ time: Double, _ start: Double, _ end: Double) -> Double {
        let x = clamp((time - start) / (end - start))
        return x * x * (3 - 2 * x)
    }

    /// Rises to 1 at `at` and falls back, within `width` on each side.
    static func bump(_ time: Double, at: Double, width: Double = 0.16) -> Double {
        let x = 1 - abs(time - at) / width
        return x <= 0 ? 0 : x * x * (3 - 2 * x)
    }

    /// Overshoots a little on the way to 1, like something landing.
    static func pop(_ time: Double, _ start: Double, _ end: Double) -> Double {
        let x = clamp((time - start) / (end - start))
        guard x > 0 else { return 0 }
        let back = 1.9
        let y = x - 1
        return 1 + (back + 1) * y * y * y + back * y * y
    }
}

/// Where the demo's fingertip is, and when it taps.
struct FingerPath {
    struct Stop {
        /// When the finger arrives.
        let time: Double
        let point: CGPoint
        var taps = false
    }

    let stops: [Stop]
    /// How long each move takes.
    var travel = 0.6
    /// A tap lands this long after arriving.
    static let tapDelay = 0.14

    func position(at time: Double) -> CGPoint {
        guard var current = stops.first else { return .zero }
        for next in stops.dropFirst() {
            if time >= next.time {
                current = next
                continue
            }
            let progress = Motion.ramp(time, max(current.time, next.time - travel), next.time)
            return CGPoint(x: current.point.x + (next.point.x - current.point.x) * progress,
                           y: current.point.y + (next.point.y - current.point.y) * progress)
        }
        return current.point
    }

    var tapTimes: [Double] { stops.filter(\.taps).map { $0.time + Self.tapDelay } }

    /// How far the fingertip is pressed in, 0...1.
    func press(at time: Double) -> Double {
        tapTimes.map { Motion.bump(time, at: $0, width: 0.14) }.max() ?? 0
    }

    /// The ring that spreads from the latest tap, 0...1, or nil with none.
    func ripple(at time: Double) -> Double? {
        guard let last = tapTimes.last(where: { $0 <= time }), time - last < 0.55 else { return nil }
        return (time - last) / 0.55
    }
}

/// The fingertip the demos move around: it shows where to tap.
struct TouchDot: View {
    let press: Double
    let ripple: Double?

    var body: some View {
        ZStack {
            if let ripple {
                Circle()
                    .stroke(Stage.amber.opacity((1 - ripple) * 0.9), lineWidth: 2.5)
                    .frame(width: 30, height: 30)
                    .scaleEffect(1 + ripple * 1.5)
            }
            Circle()
                .fill(Stage.amber.opacity(0.94))
                .overlay { Circle().stroke(.white, lineWidth: 2.5) }
                .frame(width: 30, height: 30)
                .shadow(color: .black.opacity(0.32), radius: 6, y: 4)
                .scaleEffect(1 - 0.22 * press)
        }
        .frame(width: 30, height: 30)
    }
}

/// Runs a demo: gives it the seconds since its loop began, over and over.
struct DemoClock<Content: View>: View {
    let period: Double
    /// Draws this one moment instead of playing. For still pictures.
    var fixedTime: Double?
    /// The moment shown when the system asks for less motion.
    let stillTime: Double
    @ViewBuilder var content: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        if let fixedTime {
            content(fixedTime)
        } else if reduceMotion {
            content(stillTime)
        } else {
            TimelineView(.animation) { context in
                let elapsed = max(0, context.date.timeIntervalSince(start))
                content(elapsed.truncatingRemainder(dividingBy: period))
            }
        }
    }
}

/// Draws its content at a fixed design size and scales it to the room it gets.
struct FitScale<Content: View>: View {
    let design: CGSize
    var maxScale: CGFloat = 1.35
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { proxy in
            let scale = max(0.01, min(proxy.size.width / design.width, proxy.size.height / design.height, maxScale))
            content
                .frame(width: design.width, height: design.height)
                .scaleEffect(scale)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

/// A row of bars moving like a voice.
struct WaveBars: View {
    let count: Int
    let time: Double
    /// 0 is silence, 1 is speech.
    let amplitude: Double
    var color = Stage.amber
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 3
    var maxHeight: CGFloat = 24
    var minHeight: CGFloat = 4

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(color)
                    .frame(width: barWidth, height: height(index))
            }
        }
        .frame(height: maxHeight)
    }

    private func height(_ index: Int) -> CGFloat {
        let envelope = sin(Double(index + 1) / Double(count + 1) * .pi)
        let wobble = 0.5 + 0.5 * sin(time * 8.3 + Double(index) * 1.9) * cos(time * 3.7 + Double(index) * 0.7)
        return minHeight + (maxHeight - minHeight) * amplitude * envelope * (0.25 + 0.75 * wobble)
    }
}

// MARK: - The phone the demos play on

/// The iPhone the demos play on: a whole one, or only its lower part with the
/// top fading away, for demos about the keyboard.
struct PhoneFrame<Screen: View>: View {
    enum Shape {
        case whole
        /// The bottom of a phone; its top runs off.
        case lowerPart
    }

    let screenSize: CGSize
    var shape = Shape.whole
    @ViewBuilder var screen: Screen

    private static var bezel: CGFloat { 7 }

    static func size(screen: CGSize, shape: Shape = .whole) -> CGSize {
        CGSize(width: screen.width + bezel * 2, height: screen.height + bezel * (shape == .whole ? 2 : 1))
    }

    var body: some View {
        let size = Self.size(screen: screenSize, shape: shape)
        ZStack(alignment: .bottom) {
            outline(radius: 46).fill(Color(white: 0.04))
            outline(radius: 46).strokeBorder(
                LinearGradient(colors: [.white.opacity(0.5), .white.opacity(0.12)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 1.2
            )
            screen
                .frame(width: screenSize.width, height: screenSize.height)
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(Color.gray.opacity(0.55))
                        .frame(width: 92, height: 4)
                        .padding(.bottom, 6)
                }
                .clipShape(outline(radius: 39))
                .padding(.bottom, Self.bezel)
        }
        .frame(width: size.width, height: size.height)
        .mask {
            if shape == .lowerPart {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.2),
                                       .init(color: .black, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                Rectangle()
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 30, y: 18)
    }

    private func outline(radius: CGFloat) -> UnevenRoundedRectangle {
        let top = shape == .whole ? radius : 0
        return UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: radius,
                                      bottomTrailingRadius: radius, topTrailingRadius: top, style: .continuous)
    }
}

/// The look of iOS itself inside the demos. Light, like most people's Settings.
private enum MockOS {
    static let grouped = Color(red: 0.949, green: 0.949, blue: 0.969)
    static let label = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let secondary = Color(red: 0.235, green: 0.235, blue: 0.263).opacity(0.6)
    static let separator = Color(red: 0.235, green: 0.235, blue: 0.263).opacity(0.16)
    static let green = Color(red: 0.204, green: 0.780, blue: 0.349)
}

private struct MockStatusBar: View {
    var tint = MockOS.label

    var body: some View {
        ZStack {
            Capsule().fill(.black).frame(width: 78, height: 22)
            HStack {
                Text("9:41").font(.system(size: 12, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "wifi")
                    Image(systemName: "battery.100")
                }
                .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 22)
        }
        .frame(height: 44)
    }
}

private struct MockSwitch: View {
    /// 0 is off, 1 is on.
    let on: Double

    var body: some View {
        Capsule()
            .fill(Color(red: 0.47, green: 0.47, blue: 0.50).opacity(0.28))
            .overlay { Capsule().fill(MockOS.green).opacity(on) }
            .frame(width: 44, height: 26)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(.white)
                    .frame(width: 26, height: 22)
                    .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                    .offset(x: 2 + 14 * on)
            }
    }
}

private struct MockRow<Icon: View, Trailing: View>: View {
    let title: String
    var separated = true
    var highlight = 0.0
    @ViewBuilder var icon: Icon
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 24, height: 24)
            Text(title)
                .font(.system(size: 13.5))
                .foregroundStyle(MockOS.label)
                .lineLimit(1)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 12)
        .frame(height: SettingsDemo.rowHeight)
        .background(Color.black.opacity(0.1 * highlight))
        .overlay(alignment: .bottom) {
            if separated {
                Rectangle().fill(MockOS.separator).frame(height: 0.6).padding(.leading, 46)
            }
        }
    }
}

private struct MockIconTile: View {
    let systemName: String
    let color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(color)
            .overlay {
                Image(systemName: systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
    }
}

private struct MockChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(MockOS.secondary.opacity(0.6))
    }
}

private struct MockAppIcon: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(AppTheme.primaryControl)
            .overlay { VoiceTypeMark(barColor: .white).scaleEffect(0.5) }
    }
}

private struct MockSettingsPage<Rows: View>: View {
    let title: String
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(spacing: 0) {
            MockStatusBar()
            ZStack {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MockOS.label)
                HStack {
                    Circle()
                        .fill(.white)
                        .frame(width: 30, height: 30)
                        .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                        .overlay {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(MockOS.label)
                        }
                    Spacer()
                }
                .padding(.horizontal, 14)
            }
            .frame(height: 40)
            Color.clear.frame(height: 16)
            VStack(spacing: 0) { rows }
                .background(.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 14)
            Spacer(minLength: 0)
        }
        .frame(width: SettingsDemo.screen.width, height: SettingsDemo.screen.height)
        .background(MockOS.grouped)
    }
}

/// The question iOS asks, with its two answers. `press` darkens "Allow".
private struct MockAlert: View {
    let title: String
    var dark = false
    var press = 0.0

    static let size = CGSize(width: 226, height: 126)

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(dark ? Color.white : MockOS.label)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 8) {
                answer("Don’t Allow", pressed: 0)
                answer("Allow", pressed: press)
            }
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(dark ? Color(white: 0.17) : Color(white: 0.985))
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 24, y: 10)
    }

    private func answer(_ text: String, pressed: Double) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(dark ? Color.white : MockOS.label)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background((dark ? Color.white : Color.black).opacity(0.09 + 0.16 * pressed), in: Capsule())
    }
}

// MARK: - Demo: turning the keyboard on in Settings

/// The trip through Settings, tap by tap: Keyboards, the VoiceType switch,
/// Allow Full Access, and "Allow" in the question that follows.
struct SettingsDemo: View {
    let time: Double

    static let period = 9.4
    /// A moment with everything turned on.
    static let stillTime = 7.6
    static let screen = CGSize(width: 270, height: 352)
    static let rowHeight: CGFloat = 44
    static var design: CGSize { PhoneFrame<EmptyView>.size(screen: screen) }

    private static let firstRowY: CGFloat = 44 + 40 + 16 + rowHeight / 2
    private static let switchX: CGFloat = screen.width - 14 - 12 - 22
    private static let alertCenter = CGPoint(x: screen.width / 2, y: 212)
    private static let allowPoint = CGPoint(x: alertCenter.x + 51, y: alertCenter.y + MockAlert.size.height / 2 - 14 - 17)
    private static let rest = CGPoint(x: 222, y: 300)

    private static let finger = FingerPath(stops: [
        .init(time: 0, point: rest),
        .init(time: 1.2, point: CGPoint(x: 168, y: firstRowY + rowHeight * 2), taps: true),
        .init(time: 2.9, point: CGPoint(x: switchX, y: firstRowY), taps: true),
        .init(time: 4.15, point: CGPoint(x: switchX, y: firstRowY + rowHeight), taps: true),
        .init(time: 5.5, point: allowPoint, taps: true),
        .init(time: 6.6, point: rest),
    ])

    var body: some View {
        let finger = Self.finger
        let push = Motion.ramp(time, 1.62, 2.08)
        let keyboardOn = Motion.ramp(time, 3.04, 3.26)
        let secondRow = Motion.ramp(time, 3.3, 3.62)
        let accessOn = Motion.ramp(time, 4.29, 4.51)
        let alert = Motion.ramp(time, 4.55, 4.86) * (1 - Motion.ramp(time, 5.74, 5.98))
        let done = Motion.pop(time, 6.15, 6.6)
        let loop = Motion.ramp(time, 0, 0.4) * (1 - Motion.ramp(time, 8.7, 9.2))
        let fingerShown = Motion.ramp(time, 0.25, 0.6) * (1 - Motion.ramp(time, 6.15, 6.55))

        PhoneFrame(screenSize: Self.screen) {
            ZStack(alignment: .topLeading) {
                appPage(highlight: Motion.bump(time, at: 1.42, width: 0.26))
                    .offset(x: -Self.screen.width * 0.3 * push)
                keyboardsPage(keyboardOn: keyboardOn, secondRow: secondRow, accessOn: accessOn)
                    .offset(x: Self.screen.width * (1 - push))
                    .shadow(color: .black.opacity(0.12 * push * (1 - push) * 4), radius: 10, x: -4)

                Color.black.opacity(0.28 * alert)
                MockAlert(title: "Allow Full Access for “VoiceType” Keyboards?",
                          press: Motion.bump(time, at: 5.5 + FingerPath.tapDelay, width: 0.2))
                    .scaleEffect(0.86 + 0.14 * alert)
                    .opacity(alert)
                    .position(Self.alertCenter)

                TouchDot(press: finger.press(at: time), ripple: finger.ripple(at: time))
                    .opacity(fingerShown)
                    .position(finger.position(at: time))
            }
            .opacity(loop)
            .background(MockOS.grouped)
        }
        .overlay(alignment: .topTrailing) {
            DoneBadge()
                .scaleEffect(done)
                .opacity(Motion.clamp(done) * loop)
                .offset(x: 10, y: -12)
        }
    }

    private func appPage(highlight: Double) -> some View {
        MockSettingsPage(title: "VoiceType") {
            MockRow(title: "Microphone") {
                MockIconTile(systemName: "mic.fill", color: Color(red: 1, green: 0.23, blue: 0.19))
            } trailing: {
                MockSwitch(on: 1)
            }
            MockRow(title: "Siri") {
                MockIconTile(systemName: "waveform", color: Color(red: 0.35, green: 0.34, blue: 0.84))
            } trailing: {
                MockChevron()
            }
            MockRow(title: "Keyboards", separated: false, highlight: highlight) {
                MockIconTile(systemName: "keyboard.fill", color: Color(red: 0.56, green: 0.56, blue: 0.58))
            } trailing: {
                MockChevron()
            }
        }
    }

    private func keyboardsPage(keyboardOn: Double, secondRow: Double, accessOn: Double) -> some View {
        MockSettingsPage(title: "Keyboards") {
            MockRow(title: "VoiceType", separated: secondRow > 0.5) {
                MockAppIcon()
            } trailing: {
                MockSwitch(on: keyboardOn)
            }
            MockRow(title: "Allow Full Access", separated: false) {
                MockIconTile(systemName: "lock.open.fill", color: Color(red: 0.2, green: 0.6, blue: 1))
            } trailing: {
                MockSwitch(on: accessOn)
            }
            .frame(height: Self.rowHeight * secondRow, alignment: .top)
            .opacity(secondRow)
            .clipped()
        }
    }
}

/// The amber check that lands on a demo when its last tap is done.
struct DoneBadge: View {
    var size: CGFloat = 46

    var body: some View {
        Circle()
            .fill(Stage.amber)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(Stage.inkOnCream)
            }
            .shadow(color: .black.opacity(0.3), radius: 10, y: 6)
    }
}

// MARK: - Demo: allowing the microphone

/// The microphone question and the tap that answers it, then a voice.
struct MicrophoneDemo: View {
    let time: Double
    /// Already allowed: no question, only the voice.
    var granted = false

    static let period = 6.2
    static let stillTime = 1.2
    static let screen = SettingsDemo.screen
    static var design: CGSize { SettingsDemo.design }

    private static let alertCenter = CGPoint(x: screen.width / 2, y: 252)
    private static let allowPoint = CGPoint(x: alertCenter.x + 51, y: alertCenter.y + MockAlert.size.height / 2 - 14 - 17)
    private static let finger = FingerPath(stops: [
        .init(time: 0, point: CGPoint(x: 222, y: 120)),
        .init(time: 1.55, point: allowPoint, taps: true),
        .init(time: 2.7, point: CGPoint(x: 222, y: 120)),
    ])

    var body: some View {
        let finger = Self.finger
        let alert = granted ? 0 : Motion.ramp(time, 0.35, 0.68) * (1 - Motion.ramp(time, 1.8, 2.04))
        let voice = granted ? 1 : Motion.ramp(time, 2.0, 2.5) * (1 - Motion.ramp(time, 5.1, 5.5))
        let loop = granted ? 1 : Motion.ramp(time, 0, 0.35) * (1 - Motion.ramp(time, 5.5, 5.95))
        let fingerShown = granted ? 0 : Motion.ramp(time, 0.7, 1.0) * (1 - Motion.ramp(time, 2.1, 2.5))

        PhoneFrame(screenSize: Self.screen) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    MockStatusBar(tint: Stage.cream)
                    Spacer()
                }
                VStack(spacing: 22) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(Stage.inkOnCream)
                        .frame(width: 76, height: 76)
                        .background(Stage.cream.opacity(0.35 + 0.65 * voice), in: Circle())
                        .background {
                            Circle()
                                .stroke(Stage.amber.opacity(0.5 * voice), lineWidth: 1.5)
                                .scaleEffect(1.25 + 0.12 * sin(time * 5))
                        }
                    WaveBars(count: 21, time: time, amplitude: voice, color: Stage.amber,
                             barWidth: 3.5, spacing: 4, maxHeight: 46, minHeight: 4)
                        .opacity(0.35 + 0.65 * voice)
                }
                .position(x: Self.screen.width / 2, y: granted ? 176 : 176 - 44 * alert)

                Color.black.opacity(0.4 * alert)
                MockAlert(title: "“VoiceType” Would Like to Access the Microphone", dark: true,
                          press: Motion.bump(time, at: 1.55 + FingerPath.tapDelay, width: 0.2))
                    .scaleEffect(0.86 + 0.14 * alert)
                    .opacity(alert)
                    .position(Self.alertCenter)

                TouchDot(press: finger.press(at: time), ripple: finger.ripple(at: time))
                    .opacity(fingerShown)
                    .position(finger.position(at: time))
            }
            .opacity(loop)
            .background(LinearGradient(colors: [Stage.top, Stage.bottom], startPoint: .top, endPoint: .bottom))
        }
    }
}

/// For someone who said no to the microphone: the switch in Settings that
/// turns it back on.
struct MicrophoneSettingsDemo: View {
    let time: Double

    static let period = 4.6
    static let stillTime = 3.0

    private static let switchPoint = CGPoint(x: SettingsDemo.screen.width - 14 - 12 - 22, y: 44 + 40 + 16 + SettingsDemo.rowHeight / 2)
    private static let finger = FingerPath(stops: [
        .init(time: 0, point: CGPoint(x: 222, y: 300)),
        .init(time: 1.3, point: switchPoint, taps: true),
        .init(time: 2.6, point: CGPoint(x: 222, y: 300)),
    ])

    var body: some View {
        let finger = Self.finger
        let on = Motion.ramp(time, 1.44, 1.66)
        let loop = Motion.ramp(time, 0, 0.35) * (1 - Motion.ramp(time, 3.9, 4.35))
        let fingerShown = Motion.ramp(time, 0.3, 0.6) * (1 - Motion.ramp(time, 2.0, 2.4))

        PhoneFrame(screenSize: SettingsDemo.screen) {
            ZStack(alignment: .topLeading) {
                MockSettingsPage(title: "VoiceType") {
                    MockRow(title: "Microphone") {
                        MockIconTile(systemName: "mic.fill", color: Color(red: 1, green: 0.23, blue: 0.19))
                    } trailing: {
                        MockSwitch(on: on)
                    }
                    MockRow(title: "Siri") {
                        MockIconTile(systemName: "waveform", color: Color(red: 0.35, green: 0.34, blue: 0.84))
                    } trailing: {
                        MockChevron()
                    }
                    MockRow(title: "Keyboards", separated: false) {
                        MockIconTile(systemName: "keyboard.fill", color: Color(red: 0.56, green: 0.56, blue: 0.58))
                    } trailing: {
                        MockChevron()
                    }
                }
                TouchDot(press: finger.press(at: time), ripple: finger.ripple(at: time))
                    .opacity(fingerShown)
                    .position(finger.position(at: time))
            }
            .opacity(loop)
            .background(MockOS.grouped)
        }
    }
}

// MARK: - Demos: the keyboard itself

/// The bottom of a phone with a keyboard up. Two stories play on it: getting
/// to VoiceType with the globe key, and dictating a sentence.
struct KeyboardDemo: View {
    enum Story {
        case switching
        case dictating
    }

    let story: Story
    let time: Double

    static let screen = CGSize(width: 270, height: 236)
    static var design: CGSize { PhoneFrame<EmptyView>.size(screen: screen, shape: .lowerPart) }
    static let sentence = "See you at ten tomorrow."

    static func period(_ story: Story) -> Double { story == .switching ? 4.8 : 7.4 }
    static func stillTime(_ story: Story) -> Double { story == .switching ? 0.9 : 0.8 }

    private static let fieldHeight: CGFloat = 50
    private static let globe = CGPoint(x: 31, y: 212)
    private static let mic = CGPoint(x: screen.width / 2, y: 118)
    private static let rest = CGPoint(x: 196, y: 214)

    private static let switchFinger = FingerPath(stops: [
        .init(time: 0, point: CGPoint(x: 150, y: 196)),
        .init(time: 1.05, point: globe, taps: true),
        .init(time: 2.4, point: CGPoint(x: 96, y: 206)),
    ])
    private static let dictateFinger = FingerPath(stops: [
        .init(time: 0, point: rest),
        .init(time: 1.0, point: mic, taps: true),
        .init(time: 4.3, point: mic, taps: true),
        .init(time: 5.4, point: rest),
    ])

    var body: some View {
        let finger = story == .switching ? Self.switchFinger : Self.dictateFinger
        let period = Self.period(story)
        let switched = story == .switching ? Motion.ramp(time, 1.22, 1.6) : 1
        let recording = story == .dictating
            ? Motion.ramp(time, 1.14, 1.34) * (1 - Motion.ramp(time, 4.44, 4.64)) : 0
        let typed = story == .dictating ? Motion.clamp((time - 1.7) / 2.5) : 0
        let loop = Motion.ramp(time, 0, 0.35) * (1 - Motion.ramp(time, period - 0.75, period - 0.3))
        let fingerShown = story == .switching
            ? Motion.ramp(time, 0.25, 0.55) * (1 - Motion.ramp(time, 2.0, 2.4))
            : Motion.ramp(time, 0.25, 0.55) * (1 - Motion.ramp(time, 5.0, 5.4))

        PhoneFrame(screenSize: Self.screen, shape: .lowerPart) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    field(typed: typed, caret: sin(time * 6) > 0 || recording > 0.5)
                    ZStack {
                        systemKeys.opacity(1 - switched)
                        voiceTypeKeys(recording: recording)
                            .opacity(switched)
                            .offset(y: 10 * (1 - switched))
                    }
                    .frame(height: 142)
                    systemBar(highlight: story == .switching ? Motion.bump(time, at: 1.05 + FingerPath.tapDelay, width: 0.24) : 0)
                }
                TouchDot(press: finger.press(at: time), ripple: finger.ripple(at: time))
                    .opacity(fingerShown)
                    .position(finger.position(at: time))
            }
            .opacity(loop)
            .background(LinearGradient(colors: [Stage.top, Stage.bottom], startPoint: .top, endPoint: .bottom))
        }
    }

    private func field(typed: Double, caret: Bool) -> some View {
        let count = Int((Double(Self.sentence.count) * typed).rounded(.down))
        return HStack(alignment: .center, spacing: 1) {
            Text(String(Self.sentence.prefix(count)))
                .font(.system(size: 14, design: .serif))
                .foregroundStyle(Stage.cream)
            Rectangle()
                .fill(Stage.amber)
                .frame(width: 1.5, height: 17)
                .opacity(caret ? 1 : 0)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 12)
        .frame(height: Self.fieldHeight, alignment: .bottom)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(.white.opacity(0.001))
    }

    private var systemKeys: some View {
        VStack(spacing: 7) {
            keyRow(10)
            keyRow(9).padding(.horizontal, 13)
            HStack(spacing: 4) {
                grayKey(width: 32)
                keyRow(7)
                grayKey(width: 32)
            }
            HStack(spacing: 4) {
                grayKey(width: 62)
                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DarkKeys.key).frame(height: 27)
                grayKey(width: 62)
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 8)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DarkKeys.board)
    }

    private func keyRow(_ count: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(DarkKeys.key)
                    .frame(height: 27)
            }
        }
    }

    private func grayKey(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(DarkKeys.gray)
            .frame(width: width, height: 27)
    }

    /// The VoiceType keyboard as it is: the mark, the mic bar, return, delete.
    private func voiceTypeKeys(recording: Double) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                VoiceTypeMark(barColor: DarkKeys.ink).scaleEffect(0.6).frame(width: 20, height: 18)
                (Text("Voice") + Text("Type").italic())
                    .font(.system(size: 12, weight: .medium, design: .serif))
                    .foregroundStyle(DarkKeys.ink)
                Spacer()
            }
            .padding(.leading, 14)
            .frame(height: 30)

            ZStack {
                Capsule().fill(DarkKeys.ink).opacity(1 - recording)
                Capsule().fill(DarkKeys.surface).opacity(recording)
                Capsule().stroke(Stage.live.opacity(0.4 * recording), lineWidth: 1)
                Image(systemName: "mic.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(DarkKeys.board)
                    .opacity(1 - recording)
                WaveBars(count: 11, time: time, amplitude: 1, color: Stage.live,
                         barWidth: 2.5, spacing: 3, maxHeight: 22, minHeight: 4)
                    .opacity(recording)
            }
            .frame(width: 158, height: 36)
            .padding(.top, 8)

            HStack(spacing: 9) {
                Text("return")
                    .font(.system(size: 12))
                    .foregroundStyle(DarkKeys.ink)
                    .frame(width: 112, height: 32)
                    .background(DarkKeys.surface, in: Capsule())
                Image(systemName: "delete.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DarkKeys.ink)
                    .frame(width: 32, height: 32)
                    .background(DarkKeys.gray, in: Circle())
            }
            .padding(.top, 9)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DarkKeys.board)
    }

    /// The strip under every keyboard, with the globe key that changes it.
    private func systemBar(highlight: Double) -> some View {
        HStack {
            Image(systemName: "globe")
                .font(.system(size: 17))
                .foregroundStyle(DarkKeys.ink.opacity(0.85))
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.22 * highlight), in: Circle())
            Spacer()
            Image(systemName: "mic")
                .font(.system(size: 16))
                .foregroundStyle(DarkKeys.ink.opacity(0.55))
                .frame(width: 34, height: 34)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DarkKeys.board)
    }
}

/// The keyboard in dark appearance, which is how it shows during setup.
private enum DarkKeys {
    static let board = Color(red: 0.110, green: 0.110, blue: 0.118)
    static let surface = Color(red: 0.173, green: 0.173, blue: 0.184)
    static let gray = Color(red: 0.231, green: 0.231, blue: 0.242)
    static let ink = Color(red: 0.945, green: 0.949, blue: 0.957)
    static let key = Color.white.opacity(0.3)
}

// MARK: - Sign-in hero

/// What VoiceType does, playing by itself: a voice, and the sentence it
/// becomes, a word at a time.
struct VoiceHero: View {
    let time: Double

    private struct Line {
        let tokens: [String]
        let joiner: String
    }

    private static let lines: [Line] = [
        Line(tokens: "Running five minutes late, start without me.".split(separator: " ").map(String.init), joiner: " "),
        Line(tokens: "周五下午三点开会，记得带上合同。".map(String.init), joiner: ""),
        Line(tokens: "Add oat milk and eggs to the list.".split(separator: " ").map(String.init), joiner: " "),
    ]
    private static let lineLength = 5.4
    static let period = lineLength * Double(lines.count)
    static let stillTime = 3.4

    var body: some View {
        let index = max(0, min(Self.lines.count - 1, Int(time / Self.lineLength)))
        let local = max(0, time - Double(index) * Self.lineLength)
        let line = Self.lines[index]
        let speaking = Motion.ramp(local, 0.2, 0.5) * (1 - Motion.ramp(local, 3.1, 3.4))
        let fade = 1 - Motion.ramp(local, 4.7, 5.2)

        VStack(alignment: .leading, spacing: 18) {
            Text(sentence(line, local: local))
                .font(AppTheme.serif(25))
                .lineSpacing(5)
                .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
                .opacity(fade)

            ZStack {
                Capsule().fill(Stage.cream).opacity(1 - speaking)
                Capsule().fill(Color.white.opacity(0.07)).opacity(speaking)
                Capsule().stroke(Stage.live.opacity(0.45 * speaking), lineWidth: 1)
                Image(systemName: "mic.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Stage.inkOnCream)
                    .opacity(1 - speaking)
                WaveBars(count: 13, time: time, amplitude: 1, color: Stage.live,
                         barWidth: 3, spacing: 4, maxHeight: 26, minHeight: 4)
                    .opacity(speaking)
            }
            .frame(height: 48)
        }
        .padding(22)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.04)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1)
        }
    }

    /// Each word comes in as it is "heard", between 0.6 s and 3.1 s.
    private func sentence(_ line: Line, local: Double) -> AttributedString {
        var result = AttributedString()
        let step = 2.5 / Double(line.tokens.count)
        for (index, token) in line.tokens.enumerated() {
            let start = 0.6 + Double(index) * step
            var part = AttributedString(index == line.tokens.count - 1 ? token : token + line.joiner)
            part.foregroundColor = Stage.cream.opacity(Motion.ramp(local, start, start + 0.3))
            result += part
        }
        return result
    }
}

// MARK: - Small pieces

/// An arrow that keeps nudging toward what to tap.
struct BouncingArrow: View {
    var systemName = "arrow.down"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDown = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(Stage.inkOnCream)
            .frame(width: 40, height: 40)
            .background(Stage.amber, in: Circle())
            .shadow(color: Stage.amber.opacity(0.45), radius: 10)
            .offset(y: isDown ? 5 : -5)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { isDown = true }
            }
            .accessibilityHidden(true)
    }
}

/// A ring that draws itself and a check that lands in it.
struct DrawnCheck: View {
    var size: CGFloat = 92
    /// Off for still pictures.
    var animates = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDrawn = false

    private var shown: Bool { isDrawn || !animates || reduceMotion }

    var body: some View {
        ZStack {
            Circle().stroke(Stage.creamFaint, lineWidth: 3)
            Circle()
                .trim(from: 0, to: shown ? 1 : 0)
                .stroke(Stage.amber, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(Stage.amber)
                .scaleEffect(shown ? 1 : 0.4)
                .opacity(shown ? 1 : 0)
        }
        .frame(width: size, height: size)
        .onAppear {
            withAnimation(.easeOut(duration: 0.6)) { isDrawn = true }
        }
        .accessibilityHidden(true)
    }
}
