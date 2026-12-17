//
//  MenuBarTickerApp.swift
//  MenuBarApp
//
//  Created by Nicholas Guest on 11/03/26.
//

import SwiftUI

@main struct MenuBarTickerApp: App {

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

            Picker("US Index", selection: Binding(
                get: { selectedIndex },
                set: { newValue in
                    selectedIndex = newValue
                    capitalManager.updateEpic(to: newValue)
                }
            )) {
                Text("S&P 500").tag("US500")
                Text("Nasdaq 100").tag("US100")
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
            // Isolated child view prevents the open dropdown menu from rebuilding on every tick
            MenuBarLabelView(cryptoManager: cryptoManager, capitalManager: capitalManager)
        }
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

// MARK: - Isolated Menu Bar Label View
private struct MenuBarLabelView: View {
    let cryptoManager: WebSocketManager
    let capitalManager: CapitalWebSocketManager

    var body: some View {
        let labelText = "\(cryptoManager.statusTitle) | \(capitalManager.statusTitle)"
        if let nsImage = renderMonospaceLabel(labelText) {
            Image(nsImage: nsImage)
        } else {
            Text(labelText)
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
}
