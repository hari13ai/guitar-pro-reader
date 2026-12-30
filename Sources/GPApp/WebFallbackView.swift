import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Optional fallback: the bundled single-file web version in a
/// WKWebView. The native UI is the main app; this page exists only as
/// a safety net. Replace Resources/GuitarProReader.html with the
/// latest web build when integrating (see README).
struct WebFallbackView: View {
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language.t(.webFallback))
                    .font(.headline)
                    .foregroundStyle(Theme.text)
                Spacer()
                Button(language.t(.close)) { dismiss() }
            }
            .padding(.horizontal, Theme.stripPaddingH)
            .padding(.vertical, Theme.stripPaddingV)
            .background(Theme.controlBar)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            WebViewRepresentable()
        }
        .background(Theme.background)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 640)
        #endif
    }
}

private final class WebCoordinator: NSObject, WKNavigationDelegate,
                                    WKUIDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Local bundle only; external links open in the system browser.
        if let url = navigationAction.request.url,
           !url.isFileURL, url.scheme != "about" {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    #if os(macOS)
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.begin { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }
    #endif

    // Microphone for the web practice monitor / tuner.
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}

private struct WebViewRepresentable {
    func makeCoordinator() -> WebCoordinator { WebCoordinator() }

    func makeWebView(coordinator: WebCoordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #else
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        #endif
        if let url = Bundle.main.url(forResource: "GuitarProReader",
                                     withExtension: "html") {
            webView.loadFileURL(
                url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return webView
    }
}

#if os(macOS)
extension WebViewRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
extension WebViewRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
