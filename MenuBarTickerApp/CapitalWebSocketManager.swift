//
//  CapitalWebSocketManager.swift
//  MenuBarApp
//
//  Created by Nicholas Guest on 28/11/26.
//

import AppKit
import Foundation
import Network
import Observation

@Observable
class CapitalWebSocketManager {
    var statusTitle: String = "SP: ..."

    // Credentials & Endpoints
    private let email = ProcessInfo.processInfo.environment["CAPITAL_EMAIL"] ?? Secrets.capitalEmail
    private let apiKey =
        ProcessInfo.processInfo.environment["CAPITAL_API_KEY"] ?? Secrets.capitalApiKey
    private let apiPassword =
        ProcessInfo.processInfo.environment["CAPITAL_API_PASSWORD"] ?? Secrets.capitalApiPassword

    private let restBase = "https://api-capital.backend-capital.com/api/v1"
    private let wsURL = URL(string: "wss://api-streaming-capital.backend-capital.com/connect")!

    private var webSocketTask: URLSessionWebSocketTask?
    private var reconnectTimer: Timer?
    private var pingTimer: Timer?
    private var isConnecting: Bool = false
    private var lastAuthAttempt: Date = .distantPast
    private var retryDelay: TimeInterval = 5.0

    private var cst: String?
    private var securityToken: String?
    private var epic: String = "US500"
    private var displayPrefix: String {
        epic == "US100" ? "NQ" : "SP"
    }
    private var dailyBaselinePrice: Double?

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

    func updateEpic(to newEpic: String) {
        guard epic != newEpic else { return }
        let oldEpic = epic

        // 1. Switch epic, clear old baseline, and show "Recon" immediately
        epic = newEpic
        dailyBaselinePrice = nil
        statusTitle = "\(displayPrefix): Recon"

        // 2. If the WebSocket is already open and we have tokens, swap subscriptions in-place
        if let webSocketTask,
           webSocketTask.state == .running,
           let cst,
           let securityToken {
            
            // Unsubscribe from old epic
            let unsubPayload: [String: Any] = [
                "destination": "marketData.unsubscribe",
                "correlationId": "unsub_\(oldEpic)",
                "cst": cst,
                "securityToken": securityToken,
                "payload": [
                    "epics": [oldEpic]
                ],
            ]
            sendJSON(unsubPayload)

            // Subscribe to new epic immediately on the same open socket
            let subPayload: [String: Any] = [
                "destination": "marketData.subscribe",
                "correlationId": "sub_\(newEpic)",
                "cst": cst,
                "securityToken": securityToken,
                "payload": [
                    "epics": [newEpic]
                ],
            ]
            sendJSON(subPayload)

            // Fetch the new daily baseline snapshot so the bracketed point change appears
            Task {
                if let snapshot = try? await fetchInitialMarketSnapshot(
                    cst: cst, securityToken: securityToken, targetEpic: newEpic),
                   self.epic == newEpic {
                    self.dailyBaselinePrice = snapshot.baseline
                    await MainActor.run {
                        self.statusTitle = snapshot.formattedTitle
                    }
                }
            }
        } else {
            // Fallback: socket wasn't running yet, so do a normal connect
            disconnect()
            connect(forceNewSession: false)
        }
    }


    // MARK: - Sleep / Wake & Network Lifecycle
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
            self?.connect(forceNewSession: true)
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
                    self.statusTitle = "\(self.displayPrefix): Off"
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
            connect(forceNewSession: false)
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

    func connect(forceNewSession: Bool = false) {
        // Prevent overlapping connection attempts
        guard !isConnecting else { return }

        // Enforce a minimum 5-second cooldown between REST login attempts
        if forceNewSession || cst == nil || securityToken == nil {
            let elapsed = Date().timeIntervalSince(lastAuthAttempt)
            if elapsed < 5.0 {
                scheduleReconnect(after: 5.0 - elapsed)
                return
            }
        }

        isConnecting = true

        DispatchQueue.main.async {
            self.statusTitle = "\(self.displayPrefix): Recon"
        }

        reconnectTimer?.invalidate()
        pingTimer?.invalidate()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil

        // 1. If we already have session tokens, reuse them instead of hitting POST /session
        if !forceNewSession, let cst, let securityToken {
            let targetEpic = self.epic
            Task {
                if self.dailyBaselinePrice == nil {
                    if let snapshot = try? await self.fetchInitialMarketSnapshot(
                        cst: cst, securityToken: securityToken, targetEpic: targetEpic)
                    {
                        self.dailyBaselinePrice = snapshot.baseline
                        await MainActor.run {
                            self.statusTitle = snapshot.formattedTitle
                        }
                    }
                }
                await MainActor.run {
                    self.openWebSocket()
                }
            }
            return
        }

        // 2. Otherwise, authenticate via REST (strictly rate-limited)
        lastAuthAttempt = Date()
        let targetEpic = self.epic
        Task {
            do {
                let tokens = try await fetchSessionTokens()
                self.cst = tokens.cst
                self.securityToken = tokens.securityToken
                self.retryDelay = 5.0  // Reset backoff on success

                // Fetch the baseline price BEFORE starting the WebSocket
                if let snapshot = try? await fetchInitialMarketSnapshot(
                    cst: tokens.cst, securityToken: tokens.securityToken, targetEpic: targetEpic)
                {
                    self.dailyBaselinePrice = snapshot.baseline
                    await MainActor.run {
                        self.statusTitle = snapshot.formattedTitle
                    }
                }

                await MainActor.run {
                    self.openWebSocket()
                }
            } catch let error as URLError where error.errorCode == 429 {
                print("Capital 429 Rate Limited. Backing off for \(self.retryDelay)s...")
                await MainActor.run {
                    self.isConnecting = false
                    self.statusTitle = "\(self.displayPrefix): Wait"
                    self.scheduleReconnect(after: self.retryDelay)
                    self.retryDelay = min(self.retryDelay * 2, 60.0)
                }
            } catch {
                print("Capital Auth Error: \(error)")
                await MainActor.run {
                    self.isConnecting = false
                    self.cst = nil
                    self.securityToken = nil
                    self.scheduleReconnect(after: 10.0)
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
            "encryptedPassword": false,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if httpResponse.statusCode == 429 {
            throw URLError(.init(rawValue: 429))
        }
        if !(200...299).contains(httpResponse.statusCode) {
            let errorBody = String(data: data, encoding: .utf8) ?? "No body"
            print("Capital HTTP \(httpResponse.statusCode): \(errorBody)")
            throw URLError(.userAuthenticationRequired)
        }

        guard let cst = httpResponse.value(forHTTPHeaderField: "CST"),
            let securityToken = httpResponse.value(forHTTPHeaderField: "X-SECURITY-TOKEN")
        else {
            throw URLError(.userAuthenticationRequired)
        }

        return (cst, securityToken)
    }

    private func fetchInitialMarketSnapshot(
        cst: String,
        securityToken: String,
        targetEpic: String
    ) async throws -> (baseline: Double, formattedTitle: String)? {
        guard let url = URL(string: "\(restBase)/markets/\(targetEpic)") else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(cst, forHTTPHeaderField: "CST")
        request.setValue(securityToken, forHTTPHeaderField: "X-SECURITY-TOKEN")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
            (200...299).contains(httpResponse.statusCode),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let snapshot = json["snapshot"] as? [String: Any],
            let bid = (snapshot["bid"] as? NSNumber)?.doubleValue,
            let ofr = (snapshot["offer"] as? NSNumber)?.doubleValue,
            let percentageChange = (snapshot["percentageChange"] as? NSNumber)?.doubleValue
        else {
            return nil
        }

        let mid = (bid + ofr) / 2.0
        let netChange = mid * (percentageChange / 100.0)
        let baseline = bid - netChange
        let sign = netChange >= 0 ? "+" : ""
        let prefix = targetEpic == "US100" ? "NQ" : "SP"
        let formatted = String(format: "%@: %.0f (%@%.0f)", prefix, mid, sign, netChange)

        return (baseline, formatted)
    }

    private func openWebSocket() {
            let task = URLSession.shared.webSocketTask(with: wsURL)
            self.webSocketTask = task
            task.resume()

            sendSubscription()
            startKeepAlivePing()
            receiveMessage(on: task)

            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.isConnecting = false
            }
        }

    private func sendSubscription() {
        guard let cst, let securityToken else { return }
        print("send subscription for \(epic)")
        let payload: [String: Any] = [
            "destination": "marketData.subscribe",
            "correlationId": "1",
            "cst": cst,
            "securityToken": securityToken,
            "payload": [
                "epics": [epic]
            ],
        ]
        sendJSON(payload)
    }

    private func startKeepAlivePing() {
        pingTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, let cst = self.cst, let securityToken = self.securityToken else {
                return
            }
            let pingPayload: [String: Any] = [
                "destination": "ping",
                "correlationId": "ping_1",
                "cst": cst,
                "securityToken": securityToken,
            ]
            self.sendJSON(pingPayload)
        }
    }

    private func sendJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
            let jsonString = String(data: data, encoding: .utf8)
        else { return }

        webSocketTask?.send(.string(jsonString)) { error in
            if let error {
                print("Capital Send Error: \(error)")
            }
        }
    }

    // MARK: - Message Handling & Reconnect
    private func receiveMessage(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self, self.webSocketTask === task else { return }

            switch result {
            case .success(let message):
                if case .string(let text) = message,
                   let formatted = self.parsePrice(from: text) {
                    DispatchQueue.main.async {
                        self.statusTitle = formatted
                    }
                }
                self.receiveMessage(on: task)

            case .failure(let error):
                if (error as? URLError)?.code == .cancelled { return }
                print("Capital WebSocket Disconnected: \(error)")
                self.handleDisconnection()
            }
        }
    }
    
    private func handleDisconnection() {
        DispatchQueue.main.async {
            self.statusTitle = "\(self.displayPrefix): Recon"
            self.pingTimer?.invalidate()
            self.pingTimer = nil
            self.isConnecting = false
            self.scheduleReconnect(after: 5.0)
        }
    }

    private func scheduleReconnect(after seconds: TimeInterval) {
        DispatchQueue.main.async {
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) {
                [weak self] _ in
                self?.connect(forceNewSession: false)
            }
        }
    }

    private func parsePrice(from jsonString: String) -> String? {
        if jsonString.contains("error.invalid.session.token")
            || jsonString.contains("error.null.client.token")
        {
            DispatchQueue.main.async {
                self.cst = nil
                self.securityToken = nil
                self.connect(forceNewSession: true)
            }
            return nil
        }

        guard let data = jsonString.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let destination = json["destination"] as? String,
            destination == "quote",
            let payload = json["payload"] as? [String: Any],
            let incomingEpic = payload["epic"] as? String,
            incomingEpic == epic,
            let bid = (payload["bid"] as? NSNumber)?.doubleValue,
            let ofr = (payload["ofr"] as? NSNumber)?.doubleValue
        else {
            return nil
        }

        let mid = (bid + ofr) / 2.0
        if let baseline = dailyBaselinePrice {
            let rawChange = bid - baseline
            let sign = rawChange >= 0 ? "+" : ""
            return String(format: "%@: %.0f (%@%.0f)", displayPrefix, mid, sign, rawChange)
        }

        return String(format: "%@: %.0f", displayPrefix, mid)
    }
}
