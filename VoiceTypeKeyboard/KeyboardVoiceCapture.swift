import AVFoundation
import UIKit
import WebKit

enum KeyboardVoiceCaptureEvent {
    case started(sampleRate: Double)
    /// Mono 16-bit little-endian samples.
    case samples(Data)
    case stopped
    /// `unavailable` means the microphone could not be opened here at all.
    case failed(unavailable: Bool, message: String)
}

@MainActor
protocol KeyboardVoiceCapturing: AnyObject {
    var onEvent: ((KeyboardVoiceCaptureEvent) -> Void)? { get set }
    func start()
    /// Ends the recording and reports `.stopped` once the microphone is released.
    func stop()
    /// Releases the microphone and reports nothing.
    func cancel()
}

/// Records inside the keyboard, without switching to the app.
///
/// A keyboard extension cannot open the microphone through AVFoundation. A web
/// page can: WebKit captures in its own process under the containing app's
/// microphone permission, so a tiny page inside the keyboard records and hands
/// the samples over. This is how other voice keyboards dictate without leaving
/// the host app. It is not a documented contract, so every failure here is
/// reported and the next tap starts over.
@MainActor
final class KeyboardWebVoiceCapture: NSObject, KeyboardVoiceCapturing, WKUIDelegate, WKNavigationDelegate {
    var onEvent: ((KeyboardVoiceCaptureEvent) -> Void)?

    private static let startTimeout: TimeInterval = 5
    private static let stopTimeout: TimeInterval = 1.5

    private weak var host: UIView?
    private var webView: WKWebView?
    private var messageProxy: MessageProxy?
    private var pageLoaded = false
    private var generation = 0
    private var isActive = false
    private var hasStarted = false
    private var startTimer: Timer?
    private var stopTimer: Timer?
    private var pingTimer: Timer?

    init(host: UIView) {
        self.host = host
    }

    isolated deinit {
        startTimer?.invalidate()
        stopTimer?.invalidate()
        pingTimer?.invalidate()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        webView?.removeFromSuperview()
    }

    func start() {
        invalidateTimers()
        generation += 1
        isActive = true
        hasStarted = false
        guard ensureWebView() else {
            fail(unavailable: true, message: "No view to record in")
            return
        }
        let generation = generation
        startTimer = timer(after: Self.startTimeout) { capture in
            guard capture.generation == generation, capture.isActive, !capture.hasStarted else { return }
            capture.run("cancel()")
            capture.discardWebView()
            capture.fail(unavailable: true, message: "Timeout: the microphone did not start")
        }
        if pageLoaded { run("start(\(generation))") }
    }

    func stop() {
        guard isActive else { return }
        guard hasStarted else {
            cancel()
            onEvent?(.stopped)
            return
        }
        let generation = generation
        stopTimer?.invalidate()
        stopTimer = timer(after: Self.stopTimeout) { capture in
            guard capture.generation == generation, capture.isActive else { return }
            capture.run("cancel()")
            capture.finishStop()
        }
        run("stop(\(generation))")
    }

    func cancel() {
        invalidateTimers()
        generation += 1
        isActive = false
        hasStarted = false
        run("cancel()")
    }

    private func finishStop() {
        invalidateTimers()
        isActive = false
        hasStarted = false
        onEvent?(.stopped)
    }

    private func fail(unavailable: Bool, message: String) {
        invalidateTimers()
        isActive = false
        hasStarted = false
        onEvent?(.failed(unavailable: unavailable, message: message))
    }

    private func invalidateTimers() {
        startTimer?.invalidate()
        startTimer = nil
        stopTimer?.invalidate()
        stopTimer = nil
        pingTimer?.invalidate()
        pingTimer = nil
    }

    private func timer(
        after interval: TimeInterval, repeats: Bool = false,
        _ body: @escaping @MainActor (KeyboardWebVoiceCapture) -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                body(self)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func run(_ script: String) {
        guard pageLoaded else { return }
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    private func ensureWebView() -> Bool {
        if webView != nil { return true }
        guard let host else { return false }
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // Nothing the page does is kept: no cookies, caches or site data.
        configuration.websiteDataStore = .nonPersistent()
        let proxy = MessageProxy(target: self)
        configuration.userContentController.add(proxy, name: "capture")
        messageProxy = proxy

        // WebKit only captures for a page that is part of a visible view
        // hierarchy, so the view stays on screen but far too faint to see.
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        webView.alpha = 0.02
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        webView.uiDelegate = self
        webView.navigationDelegate = self
        host.insertSubview(webView, at: 0)
        self.webView = webView
        pageLoaded = false
        // The page needs a secure origin to be offered the microphone. The
        // address is never loaded: `.invalid` cannot resolve.
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard-capture.voicetype.invalid/"))
        return true
    }

    private func discardWebView() {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        webView?.removeFromSuperview()
        webView = nil
        messageProxy = nil
        pageLoaded = false
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String,
              (message["id"] as? NSNumber)?.intValue == generation, isActive else { return }
        switch type {
        case "started":
            guard !hasStarted, let rate = (message["rate"] as? NSNumber)?.doubleValue else { return }
            hasStarted = true
            startTimer?.invalidate()
            startTimer = nil
            // The page releases the microphone by itself when these stop, so a
            // keyboard that iOS suspends or ends never leaves it open.
            pingTimer = timer(after: 1, repeats: true) { $0.run("ping()") }
            onEvent?(.started(sampleRate: rate))
        case "pcm":
            guard hasStarted, let encoded = message["data"] as? String,
                  let data = Data(base64Encoded: encoded), !data.isEmpty else { return }
            onEvent?(.samples(data))
        case "stopped":
            finishStop()
        case "error":
            // Refused or missing before the first sample means this route does
            // not work here. A failure mid-recording is just a lost recording.
            let unavailable = !hasStarted
            if unavailable { discardWebView() }
            fail(unavailable: unavailable, message: message["message"] as? String ?? "Error")
        default:
            break
        }
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        // Only this keyboard's own page, and only the microphone. The user
        // already granted VoiceType the microphone; a second prompt could not
        // even be shown inside a keyboard. If the recording was already
        // cancelled, discard the WebView so WebKit does not cache `.deny` for
        // the next recording.
        let grant = type == .microphone && frame.isMainFrame && isActive
        decisionHandler(grant ? .grant : .deny)
        if !grant && type == .microphone && frame.isMainFrame {
            discardWebView()
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        if isActive, !hasStarted { run("start(\(generation))") }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        pageFailed("Page: \(error.localizedDescription)")
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
    ) {
        pageFailed("Page: \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pageFailed("Page: the recorder stopped")
    }

    private func pageFailed(_ message: String) {
        let wasActive = isActive, wasRecording = hasStarted
        discardWebView()
        if wasActive { fail(unavailable: !wasRecording, message: message) }
    }

    @MainActor
    private final class MessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: KeyboardWebVoiceCapture?

        init(target: KeyboardWebVoiceCapture) {
            self.target = target
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.receive(message.body)
        }
    }

    /// Captures the microphone and posts 16-bit samples. `id` is the native
    /// side's generation, so events from a superseded start are dropped.
    private static let page = """
    <!doctype html><html><head><meta charset="utf-8"></head><body><script>
    var gen = 0, stream = null, ctx = null, node = null, src = null, mute = null, lastPing = 0, watchdog = null;
    function post(m) { try { window.webkit.messageHandlers.capture.postMessage(m); } catch (e) {} }
    function release() {
      if (watchdog) { clearInterval(watchdog); watchdog = null; }
      if (node) { node.onaudioprocess = null; try { node.disconnect(); } catch (e) {} node = null; }
      if (src) { try { src.disconnect(); } catch (e) {} src = null; }
      if (mute) { try { mute.disconnect(); } catch (e) {} mute = null; }
      if (stream) { stream.getTracks().forEach(function (t) { t.onended = null; t.stop(); }); stream = null; }
      if (ctx) { try { ctx.close(); } catch (e) {} ctx = null; }
    }
    function fail(id, name, text) { if (gen !== id) return; release(); post({ type: 'error', id: id, message: name + ': ' + text }); }
    async function start(id) {
      gen = id; release();
      try {
        if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) throw { name: 'NotSupportedError', message: 'no microphone access' };
        var s = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
        if (gen !== id) { s.getTracks().forEach(function (t) { t.stop(); }); return; }
        var AC = window.AudioContext || window.webkitAudioContext;
        var c;
        try { c = new AC({ sampleRate: 16000 }); } catch (e) { c = new AC(); }
        await c.resume();
        if (gen !== id) {
          s.getTracks().forEach(function (t) { t.stop(); });
          try { c.close(); } catch (e) {}
          return;
        }
        stream = s;
        ctx = c;
        src = ctx.createMediaStreamSource(s);
        node = ctx.createScriptProcessor(ctx.sampleRate > 24000 ? 1024 : 512, 1, 1);
        mute = ctx.createGain(); mute.gain.value = 0;
        node.onaudioprocess = function (e) {
          if (gen !== id) return;
          var f = e.inputBuffer.getChannelData(0), b = new Int16Array(f.length);
          for (var i = 0; i < f.length; i++) { var v = Math.max(-1, Math.min(1, f[i])); b[i] = v < 0 ? v * 0x8000 : v * 0x7fff; }
          var u = new Uint8Array(b.buffer), t = '';
          for (var j = 0; j < u.length; j += 0x2000) t += String.fromCharCode.apply(null, u.subarray(j, j + 0x2000));
          post({ type: 'pcm', id: id, data: btoa(t) });
        };
        src.connect(node); node.connect(mute); mute.connect(ctx.destination);
        s.getAudioTracks().forEach(function (t) { t.onended = function () { fail(id, 'TrackEnded', 'the microphone stopped'); }; });
        lastPing = Date.now();
        watchdog = setInterval(function () { if (Date.now() - lastPing > 3500) fail(id, 'Watchdog', 'the keyboard went away'); }, 500);
        post({ type: 'started', id: id, rate: ctx.sampleRate });
      } catch (e) {
        fail(id, (e && e.name) || 'Error', (e && e.message) || '');
      }
    }
    function stop(id) { if (gen !== id) return; release(); post({ type: 'stopped', id: id }); }
    function cancel() { gen = -1; release(); }
    function ping() { lastPing = Date.now(); }
    </script></body></html>
    """
}

/// Writes the captured samples as the same kind of AAC file the app records,
/// and measures them for the keyboard's waveform.
final class KeyboardClipWriter {
    private var file: AVAudioFile?
    private let format: AVAudioFormat
    private var frames: Int64 = 0
    private var meter = RecordingAudioLevelAutoRange()

    init(url: URL, sampleRate: Double) throws {
        guard sampleRate.isFinite, (8_000...96_000).contains(sampleRate) else { throw CocoaError(.fileWriteUnknown) }
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: sampleRate <= 24_000 ? 32_000 : 64_000
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
        self.file = file
        format = file.processingFormat
    }

    var duration: TimeInterval {
        Double(frames) / format.sampleRate
    }

    @discardableResult
    func append(_ samples: Data) throws -> RecordingAudioLevelReading {
        let count = samples.count / MemoryLayout<Int16>.size
        guard count > 0, let file,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.int16ChannelData?[0] else { return .zero }
        buffer.frameLength = AVAudioFrameCount(count)
        var squares = 0.0
        var peak = 0.0
        samples.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                channel[index] = sample
                let value = Double(sample) / 32_768
                squares += value * value
                peak = max(peak, abs(value))
            }
        }
        try file.write(from: buffer)
        frames += Int64(count)
        let rms = (squares / Double(count)).squareRoot()
        return meter.measure(
            averageDB: 20 * log10(max(rms, 1e-7)),
            peakDB: 20 * log10(max(peak, 1e-7)),
            duration: Double(count) / format.sampleRate
        )
    }

    /// The file is only complete once it is closed.
    func close() {
        file = nil
    }
}
