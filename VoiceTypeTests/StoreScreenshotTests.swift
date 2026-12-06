import StoreKitTest
import SwiftUI
import XCTest
@testable import VoiceType

/// Renders the App Store screenshots: 1320 × 2868 px on an iPhone simulator and
/// 2064 × 2752 px on an iPad one.
///
/// The keyboard in them is the real one, from the images the keyboard's own
/// layout test writes; the app pages are the app's views. Only the app being
/// typed into is drawn here. Run through `scripts/render_store_screenshots.sh`,
/// which passes the three paths below. Without them the test is skipped.
@MainActor
final class StoreScreenshotTests: XCTestCase {
    func testRenderStoreScreenshots() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let assets = environment["STORE_ASSETS"], let output = environment["STORE_OUTPUT"],
              let products = environment["STORE_PRODUCTS"] else {
            throw XCTSkip("Run scripts/render_store_screenshots.sh to render the App Store screenshots.")
        }
        let kit = Kit(pad: UIDevice.current.userInterfaceIdiom == .pad)
        let outputFolder = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)

        func keyboard(_ state: String, dark: Bool) throws -> UIImage {
            let name = "keyboard-\(state)-\(dark ? "dark" : "light")-\(Int(kit.screen.width)).png"
            return try XCTUnwrap(UIImage(contentsOfFile: URL(fileURLWithPath: assets).appendingPathComponent(name).path),
                                 "Missing \(name). Run the keyboard layout test first.")
        }

        var number = 0
        func save<Content: View>(_ slug: String, _ shot: Content) async throws {
            number += 1
            let image = try await render(shot, size: kit.canvas, scale: kit.scale)
            XCTAssertEqual(image.size.width * image.scale, kit.pad ? 2064 : 1320)
            XCTAssertEqual(image.size.height * image.scale, kit.pad ? 2752 : 2868)
            let file = outputFolder.appendingPathComponent("\(kit.pad ? "ipad" : "iphone")-\(number)-\(slug).png")
            try XCTUnwrap(image.pngData()).write(to: file, options: .atomic)
        }

        // 1. What it is.
        try await save("say-it", Shot(
            kit: kit, dark: true, logo: true, first: "Say it.", second: "It's typed.",
            detail: "A voice keyboard for the apps\nyou already use.", bleeds: false
        ) {
            Device(kit: kit, lowerPart: true, height: kit.sceneHeight) {
                ChatScene(kit: kit, dark: true, keyboard: try! keyboard("recording", dark: true),
                          typed: "Running five minutes late, start without me.")
            }
        })

        // 2. How you use it.
        try await save("tap-or-hold", Shot(
            kit: kit, dark: false, logo: false, first: "Tap to talk.", second: "Or just hold.",
            detail: "Your words land where the cursor is. You never leave the app you're in.", bleeds: false
        ) {
            Device(kit: kit, lowerPart: true, height: kit.sceneHeight) {
                MailScene(kit: kit, keyboard: try! keyboard("recording", dark: false))
            }
        })

        // 3. Live.
        try await save("live", Shot(
            kit: kit, dark: true, logo: false, first: "Watch your words", second: "appear.",
            detail: "Live mode types while you're still talking.", bleeds: false
        ) {
            Device(kit: kit, lowerPart: true, height: kit.sceneHeight) {
                NoteScene(kit: kit, keyboard: try! keyboard("recording", dark: true))
            }
        })

        // 4. Languages and vocabulary.
        let userID = "store-shot-\(UUID().uuidString)"
        defer { DictationPreferencesStore.clear(userID: userID) }
        var preferences = DictationPreferences()
        preferences.toggle(.english)
        preferences.toggle(.simplifiedChinese)
        preferences.toggle(.spanish)
        preferences.remember("Nguyen")
        preferences.remember("衢州", learned: true, heardAs: "曲周")
        preferences.remember("Saoirse", learned: true, heardAs: "Sersha")
        preferences.remember("VoiceType")
        DictationPreferencesStore.save(preferences, userID: userID)
        let dictation = try await appPage(DictationSettingsView(userID: userID), tab: .settings, standalone: true, kit: kit)
        try await save("your-words", Shot(
            kit: kit, dark: false, logo: false, first: "It learns", second: "your names.",
            detail: "Teach it a word once.\nSpeak up to three languages.", bleeds: true
        ) {
            Device(kit: kit, lowerPart: false, height: kit.screen.height) { AppScene(kit: kit, page: dictation) }
        })

        // 5. History.
        // Pinned to this morning so the times match the 9:41 status bar and
        // the grouping does not depend on when the screenshots are rendered.
        let now = Calendar.current.date(bySettingHour: 9, minute: 40, second: 0, of: Date()) ?? Date()
        let transcripts = [
            TranscriptSnapshot(id: "1", text: "Running five minutes late, start without me.",
                               createdAt: now.addingTimeInterval(-70), chargeText: "286 credits"),
            TranscriptSnapshot(id: "2", text: "周五下午三点开会，记得带上合同。",
                               createdAt: now.addingTimeInterval(-60 * 42), chargeText: "343 credits"),
            TranscriptSnapshot(id: "3", text: "Hi Priya, let's move the design review to Thursday afternoon so everyone can join.",
                               createdAt: now.addingTimeInterval(-60 * 95), chargeText: "515 credits"),
            TranscriptSnapshot(id: "4", text: "Add oat milk, eggs and coffee to the list.",
                               createdAt: now.addingTimeInterval(-60 * 190), chargeText: "258 credits"),
        ]
        let failed = [FailedTranscriptionSnapshot(id: UUID(), createdAt: now.addingTimeInterval(-60 * 12), duration: 24)]
        let history = try await appPage(
            HistoryContent(history: transcripts, failedTranscriptions: failed, retryingTranscriptionID: nil,
                           retryErrorMessage: nil, isSignedIn: true, copy: { _ in }, retry: { _ in }, delete: { _ in },
                           edit: { _ in }),
            tab: .history, kit: kit)
        try await save("history", Shot(
            kit: kit, dark: true, logo: false, first: "Nothing you say", second: "gets lost.",
            detail: "Transcripts stay on your device. If a clip fails, the recording waits for a retry.", bleeds: true
        ) {
            Device(kit: kit, lowerPart: false, height: kit.screen.height) { AppScene(kit: kit, page: history) }
        })

        // 6. Price. The packs and prices are the ones in the StoreKit file.
        let session = try SKTestSession(contentsOf: URL(fileURLWithPath: products))
        session.disableDialogs = true
        let savedBalance = SharedAccountStore.balanceText
        defer { SharedAccountStore.balanceText = savedBalance }
        let account = AccountStore(backend: SnapshotAccountBackend())
        account.apply(balance: BalancePayload(balanceUSDMicros: 100_000, balanceCreditUnits: 100_000, formatted: "100,000 credits"))
        let store = StoreKitService()
        await store.loadProducts()
        XCTAssertEqual(store.products.count, 3, "The credit packs did not load from the StoreKit file.")
        let credit = try await appPage(CreditScreen(store: store, account: account), tab: .credit, kit: kit)
        try await save("pay-as-you-go", Shot(
            kit: kit, dark: false, logo: false, first: "Pay as you go.", second: "No subscription.",
            detail: "Top up when you need to.\nCredit never expires.", bleeds: true
        ) {
            Device(kit: kit, lowerPart: false, height: kit.screen.height) { AppScene(kit: kit, page: credit) }
        })
    }

    /// One of the app's pages at the size of the device's screen below its status bar.
    private func appPage<Content: View>(_ content: Content, tab: VoiceTypeTab, standalone: Bool = false, kit: Kit) async throws -> UIImage {
        let page = ZStack {
            AppTheme.background.ignoresSafeArea()
            if standalone {
                content
            } else {
                VoiceTypeTabs(selection: .constant(tab)) { _ in
                    TabPage(maxWidth: tab == .history || tab == .settings ? PageWidth.reading : PageWidth.wide) { content }
                }
            }
        }
        .environment(\.colorScheme, .light)
        // A sheet's own bar leaves room for the status bar; a tab's page starts below it.
        let height = kit.screen.height - (standalone ? 0 : kit.statusBar)
        return try await render(page, size: CGSize(width: kit.screen.width, height: height),
                                scale: kit.scale, delay: .milliseconds(700))
    }

    private func render<Content: View>(_ content: Content, size: CGSize, scale: CGFloat,
                                       delay: Duration = .milliseconds(300)) async throws -> UIImage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let hosting = UIHostingController(rootView: content.frame(width: size.width, height: size.height))
        hosting.safeAreaRegions = []
        hosting.overrideUserInterfaceStyle = .light
        window.rootViewController = hosting
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        hosting.view.frame = window.bounds
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        await Task.yield()
        try await Task.sleep(for: delay)
        hosting.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        // App Store Connect refuses images with an alpha channel.
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: hosting.view.bounds, format: format).image { _ in
            XCTAssertTrue(hosting.view.drawHierarchy(in: hosting.view.bounds, afterScreenUpdates: true))
        }
    }
}

// MARK: - Sizes

/// The sizes of one device's screenshots, in points.
private struct Kit {
    let pad: Bool

    var canvas: CGSize { pad ? CGSize(width: 1032, height: 1376) : CGSize(width: 440, height: 956) }
    var scale: CGFloat { pad ? 2 : 3 }
    /// The screen of the device drawn in the screenshot.
    var screen: CGSize { pad ? CGSize(width: 669, height: 892) : CGSize(width: 390, height: 844) }
    var statusBar: CGFloat { pad ? 26 : 54 }
    var bezel: CGFloat { pad ? 14 : 8 }
    var radius: CGFloat { pad ? 30 : 54 }
    var deviceScale: CGFloat { pad ? 1.2 : 0.95 }
    /// How much of the screen a keyboard scene shows.
    var sceneHeight: CGFloat { pad ? 626 : 574 }
    var headline: CGFloat { pad ? 96 : 58 }
    var detail: CGFloat { pad ? 31 : 20 }
    var top: CGFloat { pad ? 96 : 82 }
    /// Text in the app being typed into.
    var body: CGFloat { pad ? 20 : 17 }
}

// MARK: - The frame

private struct Shot<Content: View>: View {
    let kit: Kit
    let dark: Bool
    let logo: Bool
    let first: String
    let second: String
    let detail: String
    /// Whether the device runs off the bottom edge.
    let bleeds: Bool
    @ViewBuilder var device: Content

    private static var green: Color { Color(red: 0.290, green: 0.337, blue: 0.239) }

    var body: some View {
        VStack(spacing: 0) {
            if logo {
                VoiceTypeLogo()
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .scaleEffect(kit.pad ? 1.7 : 1.05)
                    .padding(.bottom, kit.pad ? 44 : 26)
            }
            VStack(spacing: kit.pad ? 2 : 0) {
                Text(first)
                Text(second).italic().foregroundStyle(dark ? Stage.amber : Self.green)
            }
            .font(.system(size: kit.headline, weight: .regular, design: .serif))
            .tracking(-0.6)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(dark ? Stage.cream : Stage.inkOnCream)

            Text(detail)
                .font(.system(size: kit.detail))
                .lineSpacing(kit.pad ? 6 : 4)
                .multilineTextAlignment(.center)
                .foregroundStyle(dark ? Stage.creamSoft : Stage.inkOnCream.opacity(0.66))
                .frame(maxWidth: kit.pad ? 660 : 356)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, kit.pad ? 26 : 16)

            device
                .scaleEffect(kit.deviceScale, anchor: bleeds ? .top : .bottom)
                .frame(maxHeight: .infinity, alignment: bleeds ? .top : .bottom)
                .padding(.top, kit.pad ? 64 : 40)
                .padding(.bottom, bleeds ? 0 : (kit.pad ? 64 : 40))
        }
        .padding(.top, logo ? kit.top - (kit.pad ? 24 : 18) : kit.top)
        .padding(.horizontal, kit.pad ? 60 : 22)
        .frame(width: kit.canvas.width, height: kit.canvas.height, alignment: .top)
        .background { background }
        .clipped()
    }

    @ViewBuilder
    private var background: some View {
        if dark {
            StageBackground()
        } else {
            LinearGradient(colors: [Stage.cream, Color(red: 0.925, green: 0.893, blue: 0.826)],
                           startPoint: .top, endPoint: .bottom)
        }
    }
}

/// An iPhone or iPad: all of it, or its lower part with the top fading away.
private struct Device<Screen: View>: View {
    let kit: Kit
    let lowerPart: Bool
    /// The height of the screen shown.
    let height: CGFloat
    @ViewBuilder var screen: Screen

    var body: some View {
        let outer = CGSize(width: kit.screen.width + kit.bezel * 2, height: height + kit.bezel * (lowerPart ? 1 : 2))
        ZStack(alignment: .bottom) {
            outline(kit.radius).fill(Color(white: 0.05))
            outline(kit.radius).strokeBorder(
                LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.14)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 1.5)
            screen
                .frame(width: kit.screen.width, height: height)
                .clipShape(outline(kit.radius - kit.bezel))
                .padding(.bottom, kit.bezel)
        }
        .frame(width: outer.width, height: outer.height)
        .mask {
            if lowerPart {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.17),
                                       .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom)
            } else {
                Rectangle()
            }
        }
        .shadow(color: .black.opacity(0.32), radius: 34, y: 20)
    }

    private func outline(_ radius: CGFloat) -> UnevenRoundedRectangle {
        let top = lowerPart ? 0 : radius
        return UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: radius,
                                      bottomTrailingRadius: radius, topTrailingRadius: top, style: .continuous)
    }
}

// MARK: - What is on the device

/// One of the app's pages under a status bar.
private struct AppScene: View {
    let kit: Kit
    let page: UIImage

    var body: some View {
        let height = kit.screen.width * page.size.height / page.size.width
        ZStack(alignment: .top) {
            Color(uiColor: .systemGroupedBackground)
            Image(uiImage: page)
                .resizable()
                .frame(width: kit.screen.width, height: height)
                .frame(maxHeight: .infinity, alignment: .bottom)
            StatusBar(kit: kit, ink: .black)
        }
        .environment(\.colorScheme, .light)
    }
}

private struct StatusBar: View {
    let kit: Kit
    let ink: Color

    var body: some View {
        HStack(spacing: 6) {
            Text("9:41").font(.system(size: kit.pad ? 14 : 17, weight: .semibold))
            Spacer()
            Image(systemName: "cellularbars")
            Image(systemName: "wifi")
            Image(systemName: "battery.100percent").font(.system(size: kit.pad ? 17 : 21))
        }
        .font(.system(size: kit.pad ? 13 : 15, weight: .semibold))
        .foregroundStyle(ink)
        .padding(.horizontal, kit.pad ? 22 : 34)
        .padding(.top, kit.pad ? 2 : 12)
        .frame(height: kit.statusBar)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            if !kit.pad {
                Capsule().fill(.black).frame(width: 118, height: 34).padding(.top, 11)
            }
        }
    }
}

/// The colours of the app being typed into.
private struct HostColors {
    let dark: Bool

    var page: Color { dark ? Color(white: 0.0) : .white }
    var ink: Color { dark ? Color(white: 0.96) : Color(white: 0.08) }
    var soft: Color { dark ? Color(white: 0.6) : Color(white: 0.45) }
    var line: Color { dark ? Color(white: 0.2) : Color(white: 0.88) }
    var bubble: Color { dark ? Color(white: 0.16) : Color(red: 0.914, green: 0.914, blue: 0.929) }
    var keys: Color { dark ? Color(red: 0.110, green: 0.110, blue: 0.118) : Color(red: 0.949, green: 0.949, blue: 0.969) }
    var caret: Color { dark ? Stage.amber : Color(red: 0.878, green: 0.631, blue: 0.102) }
}

/// The real keyboard, with the strip iOS draws under it.
private struct KeyboardBlock: View {
    let kit: Kit
    let colors: HostColors
    let image: UIImage

    var body: some View {
        let height = kit.screen.width * image.size.height / image.size.width
        VStack(spacing: 0) {
            Image(uiImage: image)
                .resizable()
                .frame(width: kit.screen.width, height: height)
            HStack {
                if !kit.pad {
                    Image(systemName: "globe").font(.system(size: 24)).foregroundStyle(colors.ink.opacity(0.8))
                    Spacer()
                    Image(systemName: "mic").font(.system(size: 23)).foregroundStyle(colors.ink.opacity(0.45))
                }
            }
            .padding(.horizontal, 30)
            .frame(height: kit.pad ? 26 : 62, alignment: .top)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) {
                Capsule().fill(colors.ink.opacity(0.85)).frame(width: kit.pad ? 260 : 136, height: 5).padding(.bottom, 8)
            }
        }
        .background(colors.keys)
    }
}

private func typedText(_ text: String, colors: HostColors, pending: String = "") -> Text {
    Text(text).foregroundColor(colors.ink)
        + Text(pending).foregroundColor(colors.soft)
        + Text("\u{200A}|").foregroundColor(colors.caret).fontWeight(.light)
}

/// A conversation, with the message being dictated.
private struct ChatScene: View {
    let kit: Kit
    let dark: Bool
    let keyboard: UIImage
    let typed: String

    var body: some View {
        let colors = HostColors(dark: dark)
        VStack(spacing: 0) {
            VStack(spacing: kit.pad ? 12 : 9) {
                bubble("Dinner on Friday?", mine: false, colors: colors)
                bubble("Yes! The usual place?", mine: true, colors: colors)
                bubble("Table's booked for 7:30", mine: false, colors: colors)
                bubble("Perfect, see you there", mine: true, colors: colors)
                bubble("Everyone's here. Where are you?", mine: false, colors: colors)
            }
            .padding(.horizontal, kit.pad ? 24 : 14)
            .padding(.bottom, kit.pad ? 20 : 14)
            .frame(maxHeight: .infinity, alignment: .bottom)

            HStack(alignment: .bottom, spacing: 10) {
                Image(systemName: "plus")
                    .font(.system(size: kit.body, weight: .medium))
                    .foregroundStyle(colors.soft)
                    .frame(width: kit.body * 2.1, height: kit.body * 2.1)
                    .background(colors.bubble, in: Circle())
                HStack(alignment: .bottom) {
                    typedText(typed, colors: colors)
                        .font(.system(size: kit.body))
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: kit.body * 1.65))
                        .foregroundStyle(Stage.amber)
                }
                .padding(.leading, 15)
                .padding(.trailing, 5)
                .padding(.vertical, 5)
                .frame(minHeight: kit.body * 2.1)
                .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(colors.line, lineWidth: 1) }
            }
            .padding(.horizontal, kit.pad ? 22 : 12)
            .padding(.bottom, 10)

            KeyboardBlock(kit: kit, colors: colors, image: keyboard)
        }
        .background(colors.page)
    }

    private func bubble(_ text: String, mine: Bool, colors: HostColors) -> some View {
        Text(text)
            .font(.system(size: kit.body))
            .foregroundStyle(mine ? Color.white : colors.ink)
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(mine ? Color(red: 0.290, green: 0.337, blue: 0.239) : colors.bubble,
                        in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}

/// An email being written by voice.
private struct MailScene: View {
    let kit: Kit
    let keyboard: UIImage

    var body: some View {
        let colors = HostColors(dark: false)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                Text("New Message")
                    .font(.system(size: kit.body * 1.75, weight: .bold))
                    .foregroundStyle(colors.ink)
                    .padding(.bottom, 6)
                field("To:", "Priya Raman", colors: colors)
                field("Subject:", "Thursday's design review", colors: colors)
                typedText("Hi Priya,\n\nLet's move the design review to Thursday afternoon so everyone can join. I'll bring the new mockups.",
                          colors: colors)
                    .font(.system(size: kit.body))
                    .lineSpacing(4)
                    .padding(.top, 14)
                    .padding(.bottom, kit.pad ? 34 : 22)
            }
            .padding(.horizontal, kit.pad ? 30 : 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

            KeyboardBlock(kit: kit, colors: colors, image: keyboard)
        }
        .background(colors.page)
    }

    private func field(_ label: String, _ value: String, colors: HostColors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            (Text(label + " ").foregroundColor(colors.soft) + Text(value).foregroundColor(colors.ink))
                .font(.system(size: kit.body))
                .padding(.vertical, 12)
            Rectangle().fill(colors.line).frame(height: 1)
        }
    }
}

/// A note filling in while the voice is still going.
private struct NoteScene: View {
    let kit: Kit
    let keyboard: UIImage

    var body: some View {
        let colors = HostColors(dark: true)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: kit.pad ? 14 : 10) {
                Spacer(minLength: 0)
                Text("Lisbon in May")
                    .font(.system(size: kit.body * 1.65, weight: .bold))
                    .foregroundStyle(colors.ink)
                typedText("Fly in on the third and stay two nights in Alfama. Book the tile museum for the first morning and leave the afternoon free for the river. On the fifth,",
                          colors: colors, pending: " take the early train north to Porto")
                    .font(.system(size: kit.body * 1.06))
                    .lineSpacing(5)
                    .padding(.bottom, kit.pad ? 34 : 22)
            }
            .padding(.horizontal, kit.pad ? 30 : 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

            KeyboardBlock(kit: kit, colors: colors, image: keyboard)
        }
        .background(colors.page)
    }
}
