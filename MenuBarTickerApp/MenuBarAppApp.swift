//
//  MenuBarTickerApp.swift
//  MenuBarApp
//
//  Created by Nicholas Guest on 11/03/26.
//

import SwiftUI

@main struct MenuBarTickerApp: App {

    // Both independent WebSocket managers
    @State private var cryptoManager = WebSocketManager()
    @State private var capitalManager = CapitalWebSocketManager()
    @State private var selectedSymbol: String = "XRP_USD"
    @State private var selectedIndex: String = "US500"

    var body: some Scene {
        MenuBarExtra {
            Picker("Crypto Pair", selection: $selectedSymbol) {
                Text("BTC/USD").tag("BTC_USD")
                Text("ETH/USD").tag("ETH_USD")
                Text("XRP/USD").tag("XRP_USD")
            }
            .onChange(of: selectedSymbol) { _, newValue in
                cryptoManager.updateSymbol(to: newValue)
            }

            Picker("US Index", selection: $selectedIndex) {
                Text("S&P 500").tag("US500")
                Text("Nasdaq 100").tag("US100")
            }.onChange(of: selectedIndex) { _, newValue in
                //capitalManager.updateEpic(to: newValue)
            }

            Divider()

            Button {
                cryptoManager.connect()
                capitalManager.connect(forceNewSession: true)
            } label: {
                Label("Reconnect All", systemImage: "arrow.clockwise")
            }

            Button {
                relaunchApp()
            } label: {
                Label("Relaunch", systemImage: "arrow.triangle.2.circlepath")
            }

            Divider()

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit", systemImage: "xmark.circle.fill")
            }
        } label: {
            let labelText = "\(cryptoManager.statusTitle) | \(capitalManager.statusTitle)"
            if let nsImage = renderMonospaceLabel(labelText) {
                Image(nsImage: nsImage)
            } else {
                Text(labelText)
            }
        }
    }

    @MainActor
    private func renderMonospaceLabel(_ text: String) -> NSImage? {
        let view = Text(text)
            .font(.system(size: 13).monospacedDigit())

        let renderer = ImageRenderer(content: view)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2.0

        guard let nsImage = renderer.nsImage else { return nil }
        nsImage.isTemplate = true
        return nsImage
    }

    private func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true

        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, error in
            if let error {
                print("Relaunch failed: \(error.localizedDescription)")
                return
            }
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
