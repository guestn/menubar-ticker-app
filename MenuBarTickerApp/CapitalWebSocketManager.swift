//
//  CapitalWebSocketManager.swift
//  MenuBarApp
//
//  Created by Nicholas Guest on 28/11/26.
//

import Foundation
import Observation
import AppKit
import Network

@Observable
class CapitalWebSocketManager {
    var statusTitle: String = "SP: ..."
    
    // Credentials & Endpoints
    private let email = ProcessInfo.processInfo.environment["CAPITAL_EMAIL"] ?? ""
    private let apiKey = ProcessInfo.processInfo.environment["CAPITAL_API_KEY"] ?? ""
    private let apiPassword = ProcessInfo.processInfo.environment["CAPITAL_API_PASSWORD"] ?? ""
    
    private let restBase = "https://api-capital.backend-capital.com/api/v1"
    private let wsURL = URL(string: "wss://api-streaming-capital.backend-capital.com/connect")!
    
    private var webSocketTask: URLSessionWebSocketTask?
    private var reconnectTimer: Timer?
    private var pingTimer: Timer?
    private var isConnecting: Bool = false
    
    private var cst: String?
    private var securityToken: String?
    private let epic = "BTCUSD" // Swap to "US500" when needed
    private var dailyBaselinePrice: Double?
    private var dailyOpen: Double?
    
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "CapitalWebSocketManager.NetworkMonitor")
    private var isNetworkAvailable = false
    private var lastNetworkFingerprint: String?

    init() {
        observeSleepWake()
        observeNetwork()
    }
    
    deinit {
        pathMonitor.cancel()
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: - Sleep / Wake & Network Lifecycle (Matches your WebSocketManager)
    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter

        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.disconnect()
        }

        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.connect()
        }
    }

    private func observeNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.handleNetworkPathUpdate(path)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    private func handleNetworkPathUpdate(_ path: NWPath) {
        guard path.status == .satisfied else {
            if isNetworkAvailable {
                disconnect()
                DispatchQueue.main.async {
                    self.statusTitle = "SP: Off"
                }
            }
            isNetworkAvailable = false
            lastNetworkFingerprint = nil
            return
        }

        let fingerprint = path.availableInterfaces
            .map { "\($0.type)-\($0.name)" }
            .sorted()
            .joined(separator: ",")
        
        let wasAvailable = isNetworkAvailable
        let networkChanged = wasAvailable && lastNetworkFingerprint != fingerprint

        isNetworkAvailable = true
        lastNetworkFingerprint = fingerprint

        if !wasAvailable || networkChanged {
            connect()
        }
    }

    // MARK: - Connection & Authentication
    func disconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        pingTimer?.invalidate()
        pingTimer = nil

        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        isConnecting = false
    }

    func connect() {
        DispatchQueue.main.async {
            self.statusTitle = "SP: ..."
        }

        guard !isConnecting else { return }
        isConnecting = true

        reconnectTimer?.invalidate()
        pingTimer?.invalidate()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil

        Task {
                    do {
                        let tokens = try await fetchSessionTokens()
                        self.cst = tokens.cst
                        self.securityToken = tokens.securityToken
                        self.dailyBaselinePrice = nil

                        // Fetch initial price & daily change immediately before opening WS
                        if let initial = try? await fetchInitialMarketSnapshot(cst: tokens.cst, securityToken: tokens.securityToken) {
                            self.dailyBaselinePrice = initial.baseline
                            await MainActor.run {
                                self.statusTitle = initial.formattedTitle
                            }
                        }

                        await MainActor.run {
                            self.openWebSocket()
                        }
                    } catch {
                        print("Capital Auth Error: \(error)")
                        await MainActor.run {
                            self.isConnecting = false
                            self.handleDisconnection()
                        }
                    }
                }
    }

    private func fetchSessionTokens() async throws -> (cst: String, securityToken: String) {
        print("Attempting Capital REST login at: \(restBase)/session")
        print("Target Capital WS URL: \(wsURL.absoluteString)")
        guard let url = URL(string: "\(restBase)/session") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "X-CAP-API-KEY")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "identifier": email,
            "password": apiPassword,
            "encryptedPassword": false
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if !(200...299).contains(httpResponse.statusCode) {
            let errorBody = String(data: data, encoding: .utf8) ?? "No body"
            print("Capital HTTP \(httpResponse.statusCode): \(errorBody)")
            throw URLError(.userAuthenticationRequired)
        }

        guard let cst = httpResponse.value(forHTTPHeaderField: "CST"),
            let securityToken = httpResponse.value(forHTTPHeaderField: "X-SECURITY-TOKEN") else {
            throw URLError(.userAuthenticationRequired)
        }

        return (cst, securityToken)
    }
    
    private func fetchInitialMarketSnapshot(cst: String, securityToken: String) async throws -> (baseline: Double, formattedTitle: String)? {
            guard let url = URL(string: "\(restBase)/markets/\(epic)") else { return nil }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(cst, forHTTPHeaderField: "CST")
            request.setValue(securityToken, forHTTPHeaderField: "X-SECURITY-TOKEN")

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let snapshot = json["snapshot"] as? [String: Any],
                  let bid = snapshot["bid"] as? Double,
                  let ofr = snapshot["offer"] as? Double,
                  let netChange = snapshot["netChange"] as? Double else {
                return nil
            }

            let mid = (bid + ofr) / 2.0
            let baseline = bid - netChange
            let sign = netChange >= 0 ? "+" : ""
            let formatted = String(format: "SP: %.1f (%@%.1f)", mid, sign, netChange)

            return (baseline, formatted)
        }

    private func openWebSocket() {
        webSocketTask = URLSession.shared.webSocketTask(with: wsURL)
        webSocketTask?.resume()

        sendSubscription()
        startKeepAlivePing()
        receiveMessage()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.isConnecting = false
        }
    }

    private func sendSubscription() {
            guard let cst, let securityToken else { return }
            print("send subscription")
            let payload: [String: Any] = [
                "destination": "marketData.subscribe",
                "correlationId": "1",
                "cst": cst,
                "securityToken": securityToken,
                "payload": [
                    "epics": [epic]
                ]
            ]
            sendJSON(payload)
        }

    private func startKeepAlivePing() {
        pingTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, let cst = self.cst, let securityToken = self.securityToken else { return }
            let pingPayload: [String: Any] = [
                "destination": "ping",
                "correlationId": "ping_1",
                "cst": cst,
                "securityToken": securityToken
            ]
            self.sendJSON(pingPayload)
        }
    }

    private func sendJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let jsonString = String(data: data, encoding: .utf8) else { return }

        webSocketTask?.send(.string(jsonString)) { error in
            if let error {
                print("Capital Send Error: \(error)")
            }
        }
    }

    // MARK: - Message Handling & Reconnect
    private func receiveMessage() {
        webSocketTask?.receive { [weak self] result in
            switch result {
            case .success(let message):
                if case .string(let text) = message,
                   let formatted = self?.parsePrice(from: text) {
                    DispatchQueue.main.async {
                        self?.statusTitle = formatted
                    }
                }
                self?.receiveMessage()

            case .failure(let error):
                print("Capital WebSocket Disconnected: \(error)")
                self?.handleDisconnection()
            }
        }
    }

    private func handleDisconnection() {
        DispatchQueue.main.async {
            self.statusTitle = "SP: Recon"
            self.pingTimer?.invalidate()
            self.pingTimer = nil
            self.reconnectTimer?.invalidate()

            // Wait 3 seconds before re-authenticating to respect REST rate limits
            self.reconnectTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
                self?.connect()
            }
        }
    }

    private func parsePrice(from jsonString: String) -> String? {
            guard let data = jsonString.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let destination = json["destination"] as? String,
                  destination == "quote",
                  let payload = json["payload"] as? [String: Any],
                  let bid = payload["bid"] as? Double,
                  let ofr = payload["ofr"] as? Double else {
                return nil
            }

            let mid = (bid + ofr) / 2.0
            if let baseline = dailyBaselinePrice {
                let rawChange = bid - baseline
                let sign = rawChange >= 0 ? "+" : ""
                return String(format: "SP: %.0f (%@%.0f)", mid, sign, rawChange)
            }

            return String(format: "SP: %.0f", mid)
        }
}
