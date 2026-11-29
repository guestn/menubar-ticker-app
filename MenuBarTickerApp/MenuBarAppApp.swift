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

            Divider()

            Button {
                cryptoManager.connect()
                capitalManager.connect()
            } label: {
                Label("Reconnect All", systemImage: "arrow.clockwise")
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
                // can use .font(.system(size: 13, design: .monospaced)) for full SF Mono

            let renderer = ImageRenderer(content: view)
            // Use 2.0 (or NSScreen.main?.backingScaleFactor ?? 2.0) for Retina rendering
            renderer.scale = NSScreen.main?.backingScaleFactor ?? 2.0

            guard let nsImage = renderer.nsImage else { return nil }
            nsImage.isTemplate = true
            return nsImage
        }
}
