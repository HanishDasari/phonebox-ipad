// Added by phonebox-ipad (https://github.com/HanishDasari/phonebox-ipad), not part of upstream PhoneBox.
//
// What the Android app gives the panel and the iOS app does not (yet):
//  - keep-awake: the screen stays on while the panel is open, like Android's FLAG_KEEP_SCREEN_ON
//  - the live stream: /api/stream (server-sent events) delivered to window.onAgentStream, so state, Claude Code
//    approvals, notifications and page switches arrive at once instead of on the next one-second poll
//  - a small window.Android bridge: screen brightness (night screen), the iPad's battery, the 12/24-hour setting,
//    haptics and dictation (Speech framework)
//
// It is attached to the panel's WKWebView by two lines that scripts/apply_patches.py adds to PanelView.swift.
// Like upstream's own proxy, only the main frame with this launch's key can call it: a sandboxed Custom HTML widget
// iframe gets neither the window.Android object nor the key.

import AVFoundation
import Speech
import UIKit
import WebKit

final class IPadExtras: NSObject, WKScriptMessageHandler {
    static let messageName = "phoneboxIPad"

    /// The stream's requests (USB relay first, then the paired addresses) and the certificate pin; nil when the
    /// panel's client is gone.
    typealias StreamSource = () -> (pin: String, requests: [URLRequest])?

    private static var attached: [ObjectIdentifier: IPadExtras] = [:]

    private weak var webView: WKWebView?
    private let key = UUID().uuidString
    private let streamSource: StreamSource?
    private var observers: [NSObjectProtocol] = []
    private var streamTask: Task<Void, Never>?
    private var transport = "wifi"

    /// The system brightness from before the panel changed it, restored when the panel lets go or leaves the screen.
    private var savedBrightness: CGFloat?
    /// What the panel asked for; negative means "the system setting".
    private var wantedBrightness: CGFloat = -1

    private var speech: SpeechSession?

    // MARK: - Attaching

    /// Called by PanelView before the panel loads.
    static func attach(to webView: WKWebView, streamSource: StreamSource?) {
        let extras = IPadExtras(webView: webView, streamSource: streamSource)
        attached[ObjectIdentifier(webView)] = extras
        extras.start()
    }

    /// Called by PanelView when the panel goes away.
    static func detach(from webView: WKWebView) {
        attached.removeValue(forKey: ObjectIdentifier(webView))?.stop()
    }

    private init(webView: WKWebView, streamSource: StreamSource?) {
        self.webView = webView
        self.streamSource = streamSource
        super.init()
    }

    private func start() {
        guard let webView else { return }
        let controller = webView.configuration.userContentController
        controller.addUserScript(WKUserScript(source: bridgeScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(self, name: Self.messageName)

        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true

        let center = NotificationCenter.default
        let battery: (Notification) -> Void = { [weak self] _ in self?.pushState() }
        observers.append(center.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main, using: battery))
        observers.append(center.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main, using: battery))
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enteredBackground()
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enteringForeground()
        })

        startStream()
    }

    private func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        stopStream()
        speech?.cancel()
        speech = nil
        restoreBrightness()
        wantedBrightness = -1
        UIApplication.shared.isIdleTimerDisabled = false
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageName)
    }

    private func enteredBackground() {
        stopStream()
        speech?.cancel() // the microphone is never left open behind another app
        speech = nil
        restoreBrightness() // a brightness the panel set must not follow the user into other apps
    }

    private func enteringForeground() {
        UIApplication.shared.isIdleTimerDisabled = true
        if wantedBrightness >= 0 { applyBrightness(wantedBrightness) }
        startStream()
        pushState()
    }

    // MARK: - The panel's window.Android

    private func bridgeScript() -> String {
        """
        (function () {
          'use strict';
          var key = '\(key)';
          var state = { battery: null, is24: true, canListen: false, version: '', transport: 'wifi' };
          var post = function (cmd, args) {
            try { window.webkit.messageHandlers.\(Self.messageName).postMessage({ key: key, cmd: cmd, args: args || [] }); } catch (_) {}
          };
          var speechId = 0;
          window.__pbiPush = function (s) { if (s) for (var k in s) state[k] = s[k]; };
          window.Android = {
            battery: function () { return JSON.stringify(state.battery || { level: -1, plugged: false, temp: 0, source: '', usb: null }); },
            haptic: function () { post('haptic'); },
            buzz: function (_k, pattern) { post('buzz', [String(pattern || '')]); },
            is24Hour: function () { return !!state.is24; },
            setBrightness: function (_k, value) { post('brightness', [Number(value)]); },
            transport: function () { return state.transport || 'wifi'; },
            version: function () { return state.version || ''; },
            canListen: function () { return !!state.canListen; },
            listen: function (_k, lang, offline) { speechId += 1; post('listen', [speechId, String(lang || ''), !!offline]); return speechId; },
            stopListening: function (_k, id) { post('stopListening', [Number(id) || 0]); },
            cancelListening: function (_k, id) { post('cancelListening', [Number(id) || 0]); }
          };
          post('hello');
        })();
        """
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              body["key"] as? String == key,
              let command = body["cmd"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        switch command {
        case "hello":
            pushState()
        case "haptic":
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case "buzz":
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "brightness":
            let value = (args.first as? NSNumber)?.doubleValue ?? -1
            setBrightness(value)
        case "listen":
            guard args.count >= 3, let id = (args[0] as? NSNumber)?.intValue else { return }
            listen(id: id, language: args[1] as? String ?? "", offline: (args[2] as? NSNumber)?.boolValue ?? false)
        case "stopListening":
            if let id = (args.first as? NSNumber)?.intValue, speech?.id == id { speech?.finish() }
        case "cancelListening":
            if let id = (args.first as? NSNumber)?.intValue, speech?.id == id { speech?.cancel(); speech = nil }
        default:
            break
        }
    }

    /// Sends what window.Android answers synchronously: the battery, the clock setting, dictation, the link.
    private func pushState() {
        let device = UIDevice.current
        let level = device.batteryLevel < 0 ? -1 : Int((device.batteryLevel * 100).rounded())
        let plugged = device.batteryState == .charging || device.batteryState == .full
        let state: [String: Any] = [
            "battery": ["level": level, "plugged": plugged, "temp": 0, "source": "", "usb": NSNull()],
            "is24": Self.uses24HourClock(),
            "canListen": SpeechSession.usable,
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "transport": transport,
        ]
        run("window.__pbiPush && window.__pbiPush(\(Self.json(state)))")
    }

    private static func uses24HourClock() -> Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale.current) ?? "H"
        return !format.contains("a")
    }

    // MARK: - Brightness

    private func setBrightness(_ value: Double) {
        if value < 0 {
            wantedBrightness = -1
            restoreBrightness()
            return
        }
        wantedBrightness = CGFloat(min(1, max(0.01, value)))
        applyBrightness(wantedBrightness)
    }

    private func applyBrightness(_ value: CGFloat) {
        if savedBrightness == nil { savedBrightness = UIScreen.main.brightness }
        UIScreen.main.brightness = value
    }

    private func restoreBrightness() {
        guard let saved = savedBrightness else { return }
        UIScreen.main.brightness = saved
        savedBrightness = nil
    }

    // MARK: - Dictation

    private func listen(id: Int, language: String, offline: Bool) {
        if let running = speech {
            running.cancel() // the other widget hears "cancelled" through its own id
            speech = nil
        }
        let session = SpeechSession(id: id, language: language, offline: offline) { [weak self] kind, text, id in
            self?.speechEvent(kind: kind, text: text, id: id)
        }
        speech = session
        session.begin()
    }

    private func speechEvent(kind: String, text: String, id: Int) {
        if kind == "final" || kind == "error", speech?.id == id { speech = nil }
        run("window.onAndroidSpeech && window.onAndroidSpeech(\(Self.json(kind)), \(Self.json(String(text.prefix(1000)))), \(id))")
    }

    // MARK: - Live stream

    private func startStream() {
        guard streamTask == nil, let source = streamSource else { return }
        streamTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let target = source() else { return }
                let session = Self.streamSession(pin: target.pin)
                var opened = false
                for request in target.requests {
                    if Task.isCancelled { break }
                    do {
                        let (bytes, response) = try await session.bytes(for: request)
                        guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                        opened = true
                        let route = request.url?.host == "127.0.0.1" ? "usb" : "wifi"
                        await self?.streamOpened(route: route)
                        // Reconnect every minute, like the Android app, so a cable plugged in meanwhile is used.
                        try await Self.readEvents(bytes, until: Date().addingTimeInterval(60)) { event, data in
                            await self?.deliver(event: event, data: data)
                        }
                        break
                    } catch {
                        if opened { break } // the stream ended; start over from the first address
                    }
                }
                session.invalidateAndCancel()
                if opened { await self?.deliver(event: "close", data: "{}") }
                try? await Task.sleep(nanoseconds: opened ? 300_000_000 : 2_000_000_000)
            }
        }
    }

    private func stopStream() {
        streamTask?.cancel()
        streamTask = nil
    }

    nonisolated private static func streamSession(pin: String) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8 // the agent sends "state" every second: 8 s of silence is a dead link
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        // upstream's own pinning delegate: only the paired computer's certificate is accepted
        return URLSession(configuration: configuration, delegate: PinnedTrustDelegate(pin: pin), delegateQueue: nil)
    }

    /// Server-sent events, read byte by byte (URLSession's `lines` drops the empty lines that end an event).
    nonisolated private static func readEvents(
        _ bytes: URLSession.AsyncBytes,
        until deadline: Date,
        deliver: (String, String) async -> Void
    ) async throws {
        var line: [UInt8] = []
        var event = "message"
        var data = ""
        for try await byte in bytes {
            if Task.isCancelled { return }
            guard byte == 0x0A else { line.append(byte); continue }
            if line.last == 0x0D { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            line.removeAll(keepingCapacity: true)
            if text.isEmpty {
                if !data.isEmpty { await deliver(event, data) }
                event = "message"
                data = ""
                if Date() > deadline { return }
            } else if text.hasPrefix("event:") {
                event = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if text.hasPrefix("data:") {
                data += String(text.dropFirst(5).drop { $0 == " " })
            }
        }
    }

    @MainActor private func streamOpened(route: String) {
        transport = route
        pushState()
        deliver(event: "open", data: "{\"route\":\"\(route)\"}")
    }

    @MainActor private func deliver(event: String, data: String) {
        run("window.onAgentStream && window.onAgentStream(\(Self.json(event)), \(Self.json(data)))")
    }

    // MARK: - Helpers

    private func run(_ script: String) {
        let send: () -> Void = { [weak self] in self?.webView?.evaluateJavaScript(script, completionHandler: nil) }
        if Thread.isMainThread { send() } else { DispatchQueue.main.async(execute: send) }
    }

    /// A value as a JavaScript literal (JSON is valid JavaScript).
    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }
}

// MARK: - Dictation session

/// One dictation, with the events the panel's Dictation widget expects from the Android app:
/// "ready", "partial", "final" and "error" (codes it knows: "permission", "permission-blocked", "unavailable",
/// "offline-unsupported", "2" network, "7" nothing heard, "cancelled").
private final class SpeechSession {
    let id: Int
    private let language: String
    private let offline: Bool
    private let send: (String, String, Int) -> Void
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var heard = ""
    private var done = false
    private var tapped = false
    private var limit: Timer?

    /// The app may only ask for the microphone and speech recognition when its Info.plist explains why.
    static var usable: Bool {
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["NSMicrophoneUsageDescription"] != nil, info["NSSpeechRecognitionUsageDescription"] != nil else { return false }
        let status = SFSpeechRecognizer.authorizationStatus()
        return status != .restricted && SFSpeechRecognizer() != nil
    }

    init(id: Int, language: String, offline: Bool, send: @escaping (String, String, Int) -> Void) {
        self.id = id
        self.language = language
        self.offline = offline
        self.send = send
    }

    func begin() {
        guard Self.usable else { fail("unavailable"); return }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, !self.done else { return }
                switch status {
                case .authorized:
                    AVAudioSession.sharedInstance().requestRecordPermission { granted in
                        DispatchQueue.main.async {
                            guard !self.done else { return }
                            if granted { self.startRecognizing() } else { self.fail("permission-blocked") }
                        }
                    }
                case .denied:
                    self.fail("permission-blocked")
                default:
                    self.fail("permission")
                }
            }
        }
    }

    private func startRecognizing() {
        let recognizer = language.isEmpty ? SFSpeechRecognizer() : SFSpeechRecognizer(locale: Locale(identifier: language))
        guard let recognizer else { fail("unavailable"); return }
        guard recognizer.isAvailable else { fail("2"); return }
        if offline {
            guard recognizer.supportsOnDeviceRecognition else { fail("offline-unsupported"); return }
            request.requiresOnDeviceRecognition = true
        }
        request.shouldReportPartialResults = true

        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try audio.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let audioRequest = request
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                audioRequest.append(buffer)
            }
            tapped = true
            engine.prepare()
            try engine.start()
        } catch {
            fail("unavailable")
            return
        }

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, !self.done else { return }
                if let result {
                    self.heard = result.bestTranscription.formattedString
                    if result.isFinal { self.complete() } else { self.send("partial", self.heard, self.id) }
                } else if error != nil {
                    if self.heard.isEmpty { self.fail("7") } else { self.complete() }
                }
            }
        }
        send("ready", "", id)
        // the microphone is open for a minute at most, like on Android
        limit = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in self?.finish() }
    }

    /// Stop listening and deliver what was heard.
    func finish() {
        guard !done else { return }
        stopAudio()
        request.endAudio()
        // the recognizer answers with its final result; if it doesn't within 3 s, send what we have
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.done else { return }
            if self.heard.isEmpty { self.fail("7") } else { self.complete() }
        }
    }

    func cancel() {
        guard !done else { return }
        fail("cancelled")
    }

    private func complete() {
        guard !done else { return }
        done = true
        cleanUp()
        send("final", heard, id)
    }

    private func fail(_ code: String) {
        guard !done else { return }
        done = true
        cleanUp()
        send("error", code, id)
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
    }

    private func cleanUp() {
        limit?.invalidate()
        limit = nil
        stopAudio()
        task?.cancel()
        task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
