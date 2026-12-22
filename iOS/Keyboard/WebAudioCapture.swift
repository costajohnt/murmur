// Adapted from https://github.com/stephancill/ios-keyboard-dictation (MIT, see NOTICE).
import UIKit
import WebKit

/// Microphone capture inside a keyboard extension.
///
/// iOS refuses to record from an extension's own process, so a hidden
/// `WKWebView` calls `getUserMedia` and WebKit's media process does the
/// capture under the containing app's microphone permission. Needs Full Access.
/// Fails in Lockdown Mode. Apple documents that keyboards have no microphone,
/// so an iOS update could close this.
@MainActor
final class WebAudioCapture: NSObject {
    /// 16 kHz mono Int16 PCM and the chunk's RMS.
    var onAudio: ((Data, Float) -> Void)?
    /// The capture ended by itself: a phone call, a refused microphone, a crash.
    var onFailure: ((String) -> Void)?

    private(set) var isCapturing = false
    private let webView: WKWebView
    private var isLoaded = false
    /// Tells a late message from the previous recording apart from this one's.
    private var session = 0
    private var heartbeat: Timer?

    /// The web view must be in the window: WebKit throttles a detached one.
    init(host: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakMessageHandler(self), name: "capture")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        host.insertSubview(webView, at: 0)
        load()
    }

    private func load() {
        isLoaded = false
        // getUserMedia needs a secure origin. `.invalid` never resolves, and nothing is fetched.
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://murmur-keyboard.invalid/"))
    }

    /// Starts now, or as soon as the page has loaded.
    func start() {
        guard !isCapturing else { return }
        isCapturing = true
        session += 1
        if isLoaded { startPage() }
    }

    func stop() {
        guard isCapturing else { return }
        end()
    }

    /// What the page knows about a recording that went quiet, for the screen.
    func describeState(_ show: @escaping (String) -> Void) {
        webView.evaluateJavaScript("captureState()") { state, error in
            show(state as? String ?? "page: \(error?.localizedDescription ?? "no answer")")
        }
    }

    private func startPage() {
        // The page stops the microphone itself after 3 s without a heartbeat,
        // so a suspended or crashed keyboard never leaves it recording.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.webView.evaluateJavaScript("captureHeartbeat(); 0") }
        }
        webView.evaluateJavaScript("startCapture(\(session)); 0")
    }

    private func end() {
        isCapturing = false
        heartbeat?.invalidate()
        heartbeat = nil
        webView.evaluateJavaScript("stopCapture(); 0")
    }

    private func fail(_ reason: String) {
        guard isCapturing else { return }
        end()
        onFailure?(reason)
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        switch type {
        case "ready":
            isLoaded = true
            if isCapturing { startPage() }
        case "audio":
            guard isCapturing, message["session"] as? Int == session, let encoded = message["data"] as? String, let data = Data(base64Encoded: encoded) else { return }
            onAudio?(data, (message["rms"] as? NSNumber)?.floatValue ?? 0)
        case "failed":
            guard message["session"] as? Int == session else { return }
            fail(message["reason"] as? String ?? "unknown")
        default:
            break
        }
    }

    private static let page = """
    <!doctype html><html><body><script>
    const targetRate = 16000;
    const post = message => window.webkit.messageHandlers.capture.postMessage(message);
    const encode = samples => btoa(String.fromCharCode(...new Uint8Array(samples.buffer, 0, samples.length * 2)));
    let lastHeartbeat = 0;
    window.captureHeartbeat = () => { lastHeartbeat = performance.now(); };
    let stopCurrent = () => {};
    window.stopCapture = () => stopCurrent();
    window.captureState = () => 'idle';
    window.startCapture = async id => {
      stopCurrent();
      let stopped = false, stream, context, source, processor, watchdog;
      const session = navigator.audioSession;
      const cleanup = () => {
        if (stopped) return;
        stopped = true;
        clearInterval(watchdog);
        if (processor) { processor.onaudioprocess = null; processor.disconnect(); }
        source?.disconnect();
        stream?.getTracks().forEach(track => track.stop());
        context?.close().catch(() => {});
        try { if (session) { session.type = 'auto'; } } catch (_) {}
      };
      const fail = reason => { if (!stopped) { cleanup(); post({ type: 'failed', session: id, reason }); } };
      stopCurrent = cleanup;
      window.captureState = () => {
        const track = stream?.getAudioTracks()[0];
        return `audio ${context?.state} ${context?.currentTime.toFixed(1)} s, mic ${track?.readyState}${track?.muted ? ' muted' : ''}`;
      };
      captureHeartbeat();
      watchdog = setInterval(() => { if (performance.now() - lastHeartbeat > 3000) fail('keyboard stopped responding'); }, 500);
      try {
        try { if (session) session.type = 'play-and-record'; } catch (_) {}
        const opened = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
        });
        if (stopped) { opened.getTracks().forEach(track => track.stop()); return; }
        stream = opened;
        stream.getAudioTracks()[0].onended = () => fail('microphone taken away');
        // Made only now: creating one can take audio focus from other apps.
        context = new AudioContext({ latencyHint: 'interactive' });
        await context.resume();
        if (stopped) return;
        processor = context.createScriptProcessor(1024, 1, 1);
        processor.connect(context.destination);
        // Kept in a variable (and used in cleanup): WebKit may collect a node nothing refers to.
        source = context.createMediaStreamSource(stream);
        source.connect(processor);
        // A notification sound is enough to interrupt this. Ask for the audio back;
        // the keyboard ends the recording if it stays away.
        context.onstatechange = () => { if (!stopped && context.state !== 'running') context.resume().catch(() => {}); };
        const step = context.sampleRate / targetRate;
        let position = 0, sum = 0, count = 0;
        processor.onaudioprocess = event => {
          const input = event.inputBuffer.getChannelData(0);
          const output = new Int16Array(Math.ceil(input.length / step) + 1);
          let written = 0, energy = 0;
          for (const sample of input) {
            energy += sample * sample; sum += sample; count += 1; position += 1;
            if (position < step) continue;
            const average = Math.max(-1, Math.min(1, sum / count)) * 32767;
            sum = 0; count = 0;
            // More than once when the microphone runs below 16 kHz.
            for (; position >= step; position -= step) output[written++] = average;
          }
          if (written > 0) post({ type: 'audio', session: id, data: encode(output.subarray(0, written)), rms: Math.sqrt(energy / input.length) });
        };
      } catch (error) {
        fail(error.name + ': ' + error.message);
      }
    };
    post({ type: 'ready' });
    </script></body></html>
    """
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    /// iOS still enforces the app's own microphone permission. This only skips
    /// WebKit's extra per-site prompt, which a keyboard can't show.
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("the audio process stopped")
        load()
    }
}

/// `WKUserContentController` retains its handler; this breaks the cycle.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WebAudioCapture?
    init(_ target: WebAudioCapture) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.receive(message.body)
    }
}
