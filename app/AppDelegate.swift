import AppKit
import SwiftUI
import Foundation
import Combine
import CoreGraphics
import ApplicationServices

// MARK: - Data Models

struct DaemonStatus: Codable {
    let seq: Int?
    let frame: [Int]?
    let display: [Int]?
    let crop: [Int]?
    let out: [Int]?
    let rot: Int?
    let last_capture_ms: Double?
    let url: String?
    let running: Bool?
}

// MARK: - Kindle Controller & Lifecycle Manager

@MainActor
final class KindleController: ObservableObject {
    @Published var isStreaming: Bool = true
    @Published var isConnected: Bool = false
    @Published var rot: Int = 0
    @Published var width: Int = 1236
    @Published var height: Int = 1648
    @Published var lastCaptureMs: Double = 0
    @Published var kindleIP: String = "kindle"
    @Published var serverURL: String = ""
    @Published var lastSeq: Int = 0
    @Published var statusText: String = "Connecting..."
    @Published var isCompiling: Bool = false
    @Published var isDeploying: Bool = false
    @Published var alertMessage: String? = nil

    private var repoRoot: URL {
        Bundle.main.resourceURL!.appendingPathComponent("Kindle", isDirectory: true)
    }
    let port: Int = 8090
    private var daemonProcess: Process? = nil
    private var pollTimer: AnyCancellable? = nil
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 3.0
        config.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: config)
        self.serverURL = "http://127.0.0.1:\(port)/\(resolveToken())/"
    }

    func resolveToken() -> String {
        let fm = FileManager.default
        let stateDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".kindle-screen", isDirectory: true)
        let tokenFile = stateDir.appendingPathComponent("token")
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: tokenFile),
           let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           str.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil {
            return str
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        if let data = (token + "\n").data(using: .utf8) {
            try? data.write(to: tokenFile, options: .atomic)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
        return token
    }

    func resolveKindleIP() -> String {
        return "kindle"
    }

    func resolvePython() -> String {
        let pythonPaths = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        return pythonPaths.first(where: { FileManager.default.fileExists(atPath: $0) }) ?? "/usr/bin/python3"
    }

    private var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)/\(resolveToken())")!
    }

    // MARK: - App Startup Pipeline

    func onAppLaunch() async {
        self.kindleIP = resolveKindleIP()
        await ensureCompiledVD()
        await ensureDaemonRunning()
        startPolling()
    }

    // MARK: - Auto-Compiler for kindle_vd

    func ensureCompiledVD() async {
        let fm = FileManager.default
        let sourceURL = repoRoot.appendingPathComponent("vd/kindle_vd.m")
        let binaryURL = repoRoot.appendingPathComponent("vd/kindle_vd")

        guard fm.fileExists(atPath: sourceURL.path) else { return }

        var needsCompile = false
        if !fm.fileExists(atPath: binaryURL.path) {
            needsCompile = true
        } else if let srcAttr = try? fm.attributesOfItem(atPath: sourceURL.path),
                  let binAttr = try? fm.attributesOfItem(atPath: binaryURL.path),
                  let srcDate = srcAttr[.modificationDate] as? Date,
                  let binDate = binAttr[.modificationDate] as? Date {
            if srcDate > binDate {
                needsCompile = true
            }
        }

        if needsCompile {
            isCompiling = true
            statusText = "Compiling kindle_vd..."
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
            process.currentDirectoryURL = repoRoot.appendingPathComponent("vd")
            process.arguments = [
                "-O2", "-fobjc-arc",
                "-framework", "Foundation",
                "-framework", "AppKit",
                "-framework", "CoreGraphics",
                "-framework", "ImageIO",
                "-framework", "ScreenCaptureKit",
                "-framework", "ApplicationServices",
                "-o", binaryURL.path,
                sourceURL.path
            ]
            try? process.run()
            process.waitUntilExit()
            isCompiling = false
        }
    }

    // MARK: - Daemon Supervisor

    func ensureDaemonRunning() async {
        if await probeDaemon() {
            _ = try? await postJSON(endpoint: "ensure", body: ["action": "start"])
            isStreaming = true
            isConnected = true
            statusText = "Connected"
            return
        }

        startDaemonProcess()

        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if await probeDaemon() {
                _ = try? await postJSON(endpoint: "ensure", body: ["action": "start"])
                isStreaming = true
                isConnected = true
                statusText = "Connected"
                return
            }
        }
        statusText = "Daemon starting..."
    }

    func startDaemonProcess() {
        if daemonProcess?.isRunning == true { return }

        let stateDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kindle-screen")
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let logURL = stateDir.appendingPathComponent("display.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try? FileHandle(forWritingTo: logURL)
        logHandle?.seekToEndOfFile()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvePython())
        process.currentDirectoryURL = repoRoot
        process.arguments = ["bin/kindle-display", "--port", "\(port)"]
        process.standardOutput = logHandle ?? FileHandle.nullDevice
        process.standardError = logHandle ?? FileHandle.nullDevice

        try? process.run()
        self.daemonProcess = process
    }

    func setStreaming(_ enable: Bool) async {
        if enable {
            await ensureDaemonRunning()
        } else {
            isStreaming = false
            isConnected = false
            statusText = "Disconnected"
            _ = try? await postJSON(endpoint: "exit", body: ["action": "exit"])
            if let p = daemonProcess, p.isRunning {
                p.terminate()
            }
            daemonProcess = nil
        }
    }

    // MARK: - Polling

    func startPolling() {
        pollTimer = Timer.publish(every: 1.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self else { return }
                Task {
                    await self.pollStatus()
                }
            }
    }

    func probeDaemon() async -> Bool {
        do {
            let url = baseURL.appendingPathComponent("status")
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
            let s = try JSONDecoder().decode(DaemonStatus.self, from: data)
            applyStatus(s)
            return true
        } catch {
            return false
        }
    }

    private var failedPolls = 0

    func pollStatus() async {
        do {
            let url = baseURL.appendingPathComponent("status")
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                if isStreaming {
                    isConnected = false
                    failedPolls += 1
                    if failedPolls >= 4 {
                        statusText = "Restarting daemon..."
                        await ensureDaemonRunning()
                        failedPolls = 0
                    } else {
                        statusText = "Reconnecting..."
                    }
                }
                return
            }
            let s = try JSONDecoder().decode(DaemonStatus.self, from: data)
            applyStatus(s)
            isConnected = true
            isStreaming = true
            failedPolls = 0
            statusText = "Connected"
        } catch {
            if isStreaming {
                isConnected = false
                failedPolls += 1
                if failedPolls >= 4 {
                    statusText = "Restarting daemon..."
                    await ensureDaemonRunning()
                    failedPolls = 0
                } else {
                    statusText = "Waiting for display..."
                }
            }
        }
    }

    private func applyStatus(_ s: DaemonStatus) {
        if let r = s.rot { self.rot = r }
        if let d = s.display, d.count >= 2 {
            self.width = d[0]
            self.height = d[1]
        }
        if let seq = s.seq { self.lastSeq = seq }
        if let ms = s.last_capture_ms { self.lastCaptureMs = ms }
        if let u = s.url { self.serverURL = u }
        if let run = s.running, !run && isStreaming {
            Task {
                _ = try? await postJSON(endpoint: "ensure", body: ["action": "start"])
            }
        }
    }

    // MARK: - User Actions

    func sendBlender() async {
        _ = try? await postJSON(endpoint: "app", body: ["name": "Blender"])
    }

    func sendAllToMac() async {
        _ = try? await postJSON(endpoint: "app", body: ["action": "send_all_to_mac"])
    }

    func rotate() async {
        let next: Int
        switch rot {
        case 0: next = 90
        case 90: next = 270
        default: next = 0
        }
        _ = try? await postJSON(endpoint: "rotate", body: ["rot": next])
        await pollStatus()
    }

    func invert() async {
        _ = try? await postJSON(endpoint: "invert", body: ["invert": true])
    }

    func deployToKindle() async {
        guard !isDeploying else { return }
        isDeploying = true
        statusText = "Deploying to Kindle..."
        let script = repoRoot.appendingPathComponent("bin/deploy_kindle.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, kindleIP]
        process.currentDirectoryURL = repoRoot

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try? process.run()
        process.waitUntilExit()
        isDeploying = false
        await pollStatus()
    }

    func startNativeDisplay() async {
        statusText = "Starting Kindle Display..."
        await ensureDaemonRunning()
        await deployToKindle()
        statusText = "Kindle Display Active"
    }

    func stopNativeDisplay() async {
        statusText = "Stopping Kindle Display..."
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-o", "ConnectTimeout=4", "\(kindleIP)",
            "touch /tmp/native_display.stop; killall -9 luajit 2>/dev/null; pkill -f 'Kindle Native Display' 2>/dev/null; /mnt/us/libkh/bin/fbink -q -f -k 2>/dev/null; lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null; lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home 2>/dev/null"
        ]
        try? process.run()
        process.waitUntilExit()
        await sendAllToMac()
        await pollStatus()
        statusText = "Kindle Display Stopped"
    }

    func openWebUrl() {
        if let url = URL(string: "http://127.0.0.1:\(port)/\(resolveToken())/") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - HTTP Helper

    private func postJSON<B: Encodable>(endpoint: String, body: B) async throws -> Data {
        let url = baseURL.appendingPathComponent(endpoint)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, _) = try await session.data(for: req)
        return data
    }
}

// MARK: - SwiftUI Menu-Bar Popover View

struct KindlePopoverView: View {
    @ObservedObject var controller: KindleController
    @State private var isCopied: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header: Title, Status, and Toggle
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Kindle Screen")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.primary)
                    }

                    HStack(spacing: 5) {
                        Circle()
                            .fill(controller.isConnected ? Color.green : (controller.isStreaming ? Color.orange : Color.gray))
                            .frame(width: 7, height: 7)

                        Text(controller.statusText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { controller.isStreaming },
                    set: { newVal in
                        Task { await controller.setStreaming(newVal) }
                    }
                ))
                .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                .labelsHidden()
            }

            Divider()
                .opacity(0.4)

            // Kindle connection card
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor.opacity(0.12))
                        .frame(width: 36, height: 36)

                    Image(systemName: "ipad.landscape")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundColor(.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Kindle Paperwhite 5")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)

                    Text("\(controller.kindleIP) • \(controller.width)×\(controller.height) • \(controller.rot)°")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer()

                if controller.isConnected {
                    Text("\(Int(controller.lastCaptureMs))ms")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color(nsColor: .separatorColor).opacity(0.2))
                        .cornerRadius(5)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.45))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
            )

            // Server URL / Kindle Address Block
            VStack(alignment: .leading, spacing: 5) {
                Text("KINDLE URL")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 2)

                HStack(spacing: 8) {
                    Image(systemName: "link")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.accentColor)

                    let urlText = controller.serverURL.isEmpty
                        ? "http://127.0.0.1:\(controller.port)/\(controller.resolveToken())/"
                        : controller.serverURL

                    Text(urlText)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(urlText)

                    Spacer()

                    Button(action: {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(urlText, forType: .string)
                        isCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            isCopied = false
                        }
                    }) {
                        Text(isCopied ? "Скопійовано!" : "Копіювати")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.15))
                            .foregroundColor(.accentColor)
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.45))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                )
            }

            // Quick Actions Section
            VStack(alignment: .leading, spacing: 6) {
                Text("QUICK ACTIONS")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 2)

                VStack(spacing: 2) {
                    ActionRowButton(
                        icon: "play.circle.fill",
                        iconColor: .green,
                        title: "Start Kindle Display",
                        subtitle: controller.isDeploying ? "Launching native stream..." : "Start 45ms native e-ink client on Kindle",
                        isLoading: controller.isDeploying
                    ) {
                        Task { await controller.startNativeDisplay() }
                    }

                    ActionRowButton(
                        icon: "stop.circle.fill",
                        iconColor: .red,
                        title: "Stop Kindle Display",
                        subtitle: "Stop stream & return to Kindle home"
                    ) {
                        Task { await controller.stopNativeDisplay() }
                    }

                    ActionRowButton(
                        icon: "cube.fill",
                        iconColor: .orange,
                        title: "Move Blender to Kindle",
                        subtitle: "Pin Blender to e-ink screen"
                    ) {
                        Task { await controller.sendBlender() }
                    }

                    ActionRowButton(
                        icon: "macwindow.on.rectangle",
                        iconColor: .blue,
                        title: "Send All Windows to Mac",
                        subtitle: "Restore windows to main screen"
                    ) {
                        Task { await controller.sendAllToMac() }
                    }

                    ActionRowButton(
                        icon: "rotate.right.fill",
                        iconColor: .purple,
                        title: "Rotate Screen (\(controller.rot)°)",
                        subtitle: "Cycle 0° → 90° → 270°"
                    ) {
                        Task { await controller.rotate() }
                    }

                    ActionRowButton(
                        icon: "circle.righthalf.filled",
                        iconColor: .secondary,
                        title: "Invert Colors",
                        subtitle: "High contrast dark/light mode"
                    ) {
                        Task { await controller.invert() }
                    }

                    ActionRowButton(
                        icon: "arrow.triangle.2.circlepath",
                        iconColor: .teal,
                        title: "Deploy / Sync to Kindle",
                        subtitle: controller.isDeploying ? "Deploying assets..." : "Sync scripts & assets over SSH",
                        isLoading: controller.isDeploying
                    ) {
                        Task { await controller.deployToKindle() }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.25))
                )
            }

            Divider()
                .opacity(0.4)

            // Footer: Web View & Quit
            HStack {
                Button(action: { controller.openWebUrl() }) {
                    Label("Browser View", systemImage: "safari")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)

                Spacer()

                Button(action: { NSApp.terminate(nil) }) {
                    Label("Quit", systemImage: "power")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.horizontal, 2)
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: - Action Row Button Component

struct ActionRowButton: View {
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String
    var isLoading: Bool = false
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(iconColor.opacity(0.15))
                        .frame(width: 26, height: 26)

                    if isLoading {
                        ProgressView()
                            .scaleEffect(0.6)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(iconColor)
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.primary)

                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isHovered ? Color(nsColor: .separatorColor).opacity(0.25) : Color.clear)
            .cornerRadius(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Application Delegate & Status Item

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let controller = KindleController()
    private var lastCloseTimestamp: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Configure Status Item in System Menu Bar (top-right)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: "Kindle Screen") {
                img.isTemplate = true
                button.image = img
            }
            button.title = " Kindle"
            button.imagePosition = .imageLeft
            button.action = #selector(statusItemClicked)
            button.target = self
        }

        // Configure Menu Bar Popover
        let pop = NSPopover()
        pop.contentSize = NSSize(width: 320, height: 490)
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        pop.contentViewController = NSHostingController(
            rootView: KindlePopoverView(controller: controller)
        )
        self.popover = pop

        // Launch Controller Pipeline
        Task {
            await controller.onAppLaunch()
        }

        // Show popover on launch under the menu bar icon
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.showPopover()
        }
    }

    func popoverWillClose(_ notification: Notification) {
        lastCloseTimestamp = Date().timeIntervalSinceReferenceDate
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return true
    }

    @objc private func statusItemClicked() {
        let now = Date().timeIntervalSinceReferenceDate
        if popover.isShown {
            popover.performClose(nil)
        } else if now - lastCloseTimestamp > 0.25 {
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let popWin = popover.contentViewController?.view.window {
            popWin.makeKeyAndOrderFront(nil)
        }
    }
}

// MARK: - Application Entry Point

@main
enum AppLauncher {
    static var delegate: AppDelegate?
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let del = AppDelegate()
        self.delegate = del
        app.delegate = del
        app.run()
    }
}
