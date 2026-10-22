import SwiftUI
import WebKit

/// Hosts the SwingCoach web app (the same page GitHub Pages serves) and
/// bridges it to the native Bluetooth engine:
///   page  -> native : webkit.messageHandlers.swingcoach.postMessage({cmd})
///   native -> page  : window._nativeStatus(...) / window._nativeSamples([...])
struct WebContainer: UIViewRepresentable {
    let ble: DotBluetoothManager

    static let appURL = URL(string: "https://dgeneau.github.io/Golf-Analysis/")!

    func makeCoordinator() -> Coordinator { Coordinator(ble: ble) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true

        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "swingcoach")
        // Mark native mode before any page script runs.
        let flag = WKUserScript(source: "window.__SWINGCOACH_NATIVE = true;",
                                injectionTime: .atDocumentStart,
                                forMainFrameOnly: true)
        controller.addUserScript(flag)
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // The app UI must never scale like a web page. The page's viewport
        // meta (user-scalable=no) is the primary lock; this pins the webview's
        // own zoom as belt-and-braces. Map zoom is unaffected (Leaflet handles
        // pinches itself).
        webView.scrollView.bouncesZoom = false
        webView.scrollView.minimumZoomScale = 1
        webView.scrollView.maximumZoomScale = 1
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.941, green: 0.929, blue: 0.886, alpha: 1)  // Downrange paper
        webView.navigationDelegate = context.coordinator
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        #endif

        // The BLE engine and the watch link push JS into whichever page is loaded.
        let evaluate: (String) -> Void = { [weak webView] js in
            DispatchQueue.main.async {
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }
        ble.evaluator = evaluate
        WatchLink.shared.evaluator = evaluate
        WatchLink.shared.start()
        LocationTrail.shared.evaluator = evaluate
        SwingAudio.shared.evaluator = evaluate   // the strike channel: see SwingAudio.swift
        BallCam.shared.evaluator = evaluate      // the ball camera: see BallCam.swift

        webView.load(URLRequest(url: WebContainer.appURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let ble: DotBluetoothManager
        init(ble: DotBluetoothManager) { self.ble = ble }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "swingcoach",
                  let body = message.body as? [String: Any],
                  let cmd = body["cmd"] as? String else { return }
            switch cmd {
            case "connect":
                let choose = body["choose"] as? Bool ?? false
                if choose { ble.forgetSensor() }
                ble.connect(choose: choose)
                LocationTrail.shared.start()   // native GPS trail: places
            case "pick": ble.pick(id: body["id"] as? String ?? "")   // locked-phone swings
            case "micOn": SwingAudio.shared.start()
            case "micOff": SwingAudio.shared.stop()
            case "ballCamSetup": BallCam.shared.openSetup()
            case "ballCamOff": BallCam.shared.stop()
            case "watchQuery": WatchLink.shared.report()
            case "watchStart":
                WatchLink.shared.startSession()
                LocationTrail.shared.start()   // round mode still wants the GPS trail
            case "watchStop": WatchLink.shared.stopSession()
            case "watchCtx":
                if let json = body["json"] as? String { WatchLink.shared.pushContext(json) }
            case "watchCourse":
                if let json = body["json"] as? String { WatchLink.shared.sendCourse(json) }
            case "disconnect":
                ble.disconnect()
                LocationTrail.shared.stop()
                SwingAudio.shared.stop()
            default: break
            }
        }

        // The webview is full-bleed and env(safe-area-inset-*) reads 0 inside
        // it, so hand the page the real insets as CSS variables instead.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Navigation can reset the scroll view's zoom range — re-pin it.
            webView.scrollView.minimumZoomScale = 1
            webView.scrollView.maximumZoomScale = 1
            let ins = webView.safeAreaInsets
            let js = "document.documentElement.style.setProperty('--sat','\(max(ins.top, 20))px');"
                   + "document.documentElement.style.setProperty('--sab','\(max(ins.bottom, 16))px');"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        // Simple offline fallback: show a retry page instead of a white screen.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            let html = """
            <!doctype html><meta name=viewport content="width=device-width,initial-scale=1">
            <body style="background:#f0ede2;color:#23221c;font-family:-apple-system;display:flex;\
            align-items:center;justify-content:center;height:100vh;margin:0;text-align:center">
            <div><h2>Downrange needs internet for first load</h2>
            <p style="color:#6b6558">Connect once and the app is cached for the course.</p>
            <button style="font-size:17px;padding:12px 24px;border-radius:10px;border:0;\
            background:#3c4a30;color:#f0ede2"
            onclick="location.href='\(WebContainer.appURL)'">Retry</button></div>
            """
            webView.loadHTMLString(html, baseURL: nil)
        }
    }
}
