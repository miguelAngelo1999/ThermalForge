//
//  Daemon.swift
//  ThermalForge
//
//  Privileged daemon that runs as root via launchd.
//  Listens on a Unix socket so the app can control fans without sudo.
//
//  Security model (PR #13/#1):
//  - Socket at /var/run/thermalforge.sock (root-owned, not /tmp)
//  - Mode 0660 root:staff: allows console GUI user to connect; peer-UID check enforces auth
//  - Every connection authenticated via getpeereid():
//      accepted: root (UID 0) or current console GUI user
//      rejected: all other UIDs → "error: unauthorized client"
//  - install: always launchctl bootout before bootstrap to prevent
//    label-collision errors on reinstall (Bootstrap failed: 5)
//

import Darwin
import Foundation
import IOKit.pwr_mgt

// MARK: - Constants

public enum ThermalForgeDaemon {
    /// Socket in /var/run — root-owned, survives reboot cleanup unlike /tmp
    public static let socketPath = "/var/run/thermalforge.sock"
    public static let plistPath = "/Library/LaunchDaemons/com.thermalforge.daemon.plist"
    public static let installPath = "/usr/local/bin/thermalforge"
    public static let label = "com.thermalforge.daemon"

    /// Check if the daemon socket exists and accepts connections.
    public static var isRunning: Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // 3-second timeout so callers don't hang
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        setPath(&addr, socketPath)

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }
}

// MARK: - Daemon Client

public enum DaemonError: Error, CustomStringConvertible {
    case notRunning
    case connectionFailed
    case timedOut
    case unauthorized
    case commandFailed(String)

    public var description: String {
        switch self {
        case .notRunning:
            return "ThermalForge daemon is not running. Run: sudo thermalforge install"
        case .connectionFailed:
            return "Failed to connect to daemon socket"
        case .timedOut:
            return "Daemon did not respond in time"
        case .unauthorized:
            return "Daemon rejected connection: not an authorized user"
        case .commandFailed(let msg):
            return "Daemon error: \(msg)"
        }
    }
}

public final class DaemonClient {
    public init() {}

    /// Convenience: check whether the daemon is reachable before attempting a command.
    public static var isDaemonRunning: Bool { ThermalForgeDaemon.isRunning }

    /// Send a command to the daemon and return the response.
    /// Applies 5-second send/receive timeouts so callers never hang indefinitely.
    public func send(_ command: String) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonError.connectionFailed }
        defer { close(fd) }

        // 5-second socket timeouts — prevents the 10s busy-poll hang (#22)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        setPath(&addr, ThermalForgeDaemon.socketPath)

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { throw DaemonError.notRunning }

        // Send command
        let cmdData = Array((command + "\n").utf8)
        let sent = cmdData.withUnsafeBufferPointer { buf in
            write(fd, buf.baseAddress!, buf.count)
        }
        if sent < 0 {
            throw errno == EAGAIN ? DaemonError.timedOut : DaemonError.connectionFailed
        }

        // Read response
        var buffer = [UInt8](repeating: 0, count: 8192)
        let n = read(fd, &buffer, buffer.count - 1)
        if n < 0 {
            throw errno == EAGAIN ? DaemonError.timedOut : DaemonError.connectionFailed
        }
        guard n > 0 else { throw DaemonError.connectionFailed }

        let response = String(bytes: buffer[0..<n], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if response == "error: unauthorized client" { throw DaemonError.unauthorized }
        if response.hasPrefix("error:") {
            throw DaemonError.commandFailed(
                String(response.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            )
        }

        return response
    }

    /// Send a FanCommand to the daemon.
    public func execute(_ command: FanCommand) throws {
        let cmdString: String
        switch command {
        case .setMax:          cmdString = "max"
        case .setRPM(let rpm): cmdString = "set \(Int(rpm))"
        case .resetAuto:       cmdString = "auto"
        }
        _ = try send(cmdString)
    }
}

// MARK: - Daemon Server

public final class DaemonServer {
    private let socketFD: Int32
    private let fanControl: FanControl
    /// Serializes all SMC access — prevents data race between client handler and watchdog
    private let smcLock = NSLock()
    /// Last fan command — re-applied after sleep/wake
    private var lastCommand: String?
    /// Heartbeat: last time the app checked in
    private var lastHeartbeat: Date?
    private let heartbeatLock = NSLock()

    public init(fanControl: FanControl) throws {
        self.fanControl = fanControl

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ThermalForgeError.smcConnectionFailed
        }
        self.socketFD = fd

        // Remove stale socket from previous runs
        unlink(ThermalForgeDaemon.socketPath)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        setPath(&addr, ThermalForgeDaemon.socketPath)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw ThermalForgeError.writeFailed("bind() failed: \(errno)")
        }

        // 0660 root:staff — allows the console GUI user (gid 20/staff) to connect.
        // The peer-UID check in isAuthorized() rejects any non-root, non-console process
        // that connects, so group-read/write here does not open fan control to all users.
        chmod(ThermalForgeDaemon.socketPath, 0o660)
        chown(ThermalForgeDaemon.socketPath, 0, 20) // root:staff

        guard listen(fd, 5) == 0 else {
            close(fd)
            throw ThermalForgeError.writeFailed("listen() failed")
        }
    }

    /// Run the server loop (blocks forever)
    public func run() {
        NSLog("ThermalForge daemon: listening on %@", ThermalForgeDaemon.socketPath)
        registerWakeNotification()
        startHeartbeatWatchdog()

        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                autoreleasepool {
                    let clientFD = accept(socketFD, nil, nil)
                    guard clientFD >= 0 else { return }
                    // Bound client read/write so a stalled peer can never wedge the accept loop
                    var tv = timeval(tv_sec: 2, tv_usec: 0)
                    setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    // Authenticate before doing anything else
                    if isAuthorized(clientFD) {
                        handleClient(clientFD)
                    } else {
                        NSLog("ThermalForge daemon: rejected unauthorized connection")
                        let msg = "error: unauthorized client\n"
                        _ = msg.withCString { write(clientFD, $0, strlen($0)) }
                    }
                    close(clientFD)
                }
            }
        }

        RunLoop.main.run()
    }

    // MARK: - Peer Authentication

    /// Accept connections only from root or the current console GUI user.
    /// Uses getpeereid() — available on macOS, returns the peer process's UID/GID.
    private func isAuthorized(_ fd: Int32) -> Bool {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0 else {
            // getpeereid failed — deny by default
            return false
        }
        // Always allow root
        if peerUID == 0 { return true }
        // Allow the current console user (logged-in GUI session owner)
        if let consoleUID = consoleUserUID(), peerUID == consoleUID { return true }
        return false
    }

    /// Returns the UID of the user currently logged in to the GUI console,
    /// or nil if no one is logged in. Uses SCDynamicStore to read
    /// the console user — handles fast user switching correctly.
    private func consoleUserUID() -> uid_t? {
        // /dev/console is owned by the console user — stat it for UID
        var st = stat()
        guard stat("/dev/console", &st) == 0 else { return nil }
        return st.st_uid
    }

    // MARK: - Heartbeat Watchdog

    private func startHeartbeatWatchdog() {
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                autoreleasepool {
                    Thread.sleep(forTimeInterval: 5)

                    heartbeatLock.lock()
                    let lastBeat = lastHeartbeat
                    let hasManualControl = lastCommand != nil
                    heartbeatLock.unlock()

                    guard let beat = lastBeat, hasManualControl else { return }

                    if Date().timeIntervalSince(beat) > 15 {
                        smcLock.lock()
                        // Re-verify under smcLock so a fresh heartbeat or wake refresh isn't clobbered
                        heartbeatLock.lock()
                        let stillStale = (lastCommand != nil) && (lastHeartbeat.map { Date().timeIntervalSince($0) > 15 } ?? false)
                        heartbeatLock.unlock()

                        guard stillStale else {
                            smcLock.unlock()
                            return
                        }

                        NSLog("ThermalForge daemon: heartbeat timeout — resetting fans to auto")
                        let ok: Bool
                        do { try fanControl.resetAuto(); ok = true }
                        catch { NSLog("ThermalForge daemon: watchdog reset failed: %@", "\(error)"); ok = false }
                        smcLock.unlock()

                        if ok {
                            heartbeatLock.lock()
                            lastCommand = nil
                            lastHeartbeat = nil
                            heartbeatLock.unlock()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Sleep/Wake

    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0

    private func registerWakeNotification() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(
            refcon, &notifyPort, { (refcon, _, messageType, messageArgument) in
                guard let refcon = refcon else { return }
                let server = Unmanaged<DaemonServer>.fromOpaque(refcon).takeUnretainedValue()
                let kSystemHasPoweredOn: UInt32 = 0xe0000300
                let kSystemWillSleep: UInt32    = 0xe0000280
                let kCanSystemSleep: UInt32     = 0xe0000270
                switch messageType {
                case kSystemHasPoweredOn:
                    server.handleWake()
                case kSystemWillSleep, kCanSystemSleep:
                    IOAllowPowerChange(server.rootPort, numericCast(Int(bitPattern: messageArgument)))
                default: break
                }
            }, &notifier
        )
        guard rootPort != 0, let notifyPort = notifyPort else {
            NSLog("ThermalForge daemon: failed to register for power notifications")
            return
        }
        let source = IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        NSLog("ThermalForge daemon: registered for wake notifications")
    }

    private func handleWake() {
        heartbeatLock.lock()
        let pendingCommand = lastCommand
        // Refresh heartbeat on wake so the watchdog gives the app a fresh 15s grace window
        if pendingCommand != nil {
            lastHeartbeat = Date()
        }
        heartbeatLock.unlock()

        guard let command = pendingCommand else { return }
        NSLog("ThermalForge daemon: woke — scheduling re-apply: %@", command)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) { [self] in
            // Re-read under lock in case the app already sent auto or a newer command after wake
            heartbeatLock.lock()
            let currentCommand = lastCommand
            heartbeatLock.unlock()
            guard let commandToApply = currentCommand else { return }

            smcLock.lock()
            defer { smcLock.unlock() }
            let parts = commandToApply.split(separator: " ")
            do {
                switch parts.first.map(String.init) {
                case "max": try fanControl.setMax()
                case "set":
                    if let rpm = parts.dropFirst().first.flatMap({ Float($0) }) {
                        try fanControl.setAllFans(rpm: rpm)
                    }
                default: break
                }
                NSLog("ThermalForge daemon: re-applied after wake")
            } catch {
                NSLog("ThermalForge daemon: wake re-apply failed: %@", "\(error)")
            }
        }
    }

    // MARK: - Command Handler

    private func handleClient(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 256)
        let n = read(fd, &buffer, buffer.count - 1)
        guard n > 0 else { return }

        let command = String(bytes: buffer[0..<n], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        NSLog("ThermalForge daemon: received: %@", command)

        let response: String
        smcLock.lock()
        defer { smcLock.unlock() }
        do {
            let parts = command.split(separator: " ")
            switch parts.first.map(String.init) {
            case "max":
                try fanControl.setMax()
                heartbeatLock.lock(); lastCommand = "max"; lastHeartbeat = Date(); heartbeatLock.unlock()
                response = "ok"
            case "auto":
                try fanControl.resetAuto()
                heartbeatLock.lock(); lastCommand = nil; lastHeartbeat = nil; heartbeatLock.unlock()
                response = "ok"
            case "set":
                guard parts.count >= 2, let rpm = Float(parts[1]) else {
                    response = "error: usage: set <rpm>"; break
                }
                try fanControl.setAllFans(rpm: rpm)
                heartbeatLock.lock(); lastCommand = command; lastHeartbeat = Date(); heartbeatLock.unlock()
                response = "ok"
            case "status":
                let status = try fanControl.status()
                let data = try JSONEncoder().encode(status)
                response = String(data: data, encoding: .utf8) ?? "error: encode failed"
            case "heartbeat":
                heartbeatLock.lock(); lastHeartbeat = Date(); heartbeatLock.unlock()
                response = "ok"
            default:
                response = "error: unknown command '\(command)'"
            }
        } catch {
            response = "error: \(error)"
        }

        let responseBytes = Array((response + "\n").utf8)
        _ = responseBytes.withUnsafeBufferPointer { buf in
            write(fd, buf.baseAddress!, buf.count)
        }
    }

    deinit {
        close(socketFD)
        unlink(ThermalForgeDaemon.socketPath)
    }
}

// MARK: - Helpers

private func setPath(_ addr: inout sockaddr_un, _ path: String) {
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dest in
            _ = strlcpy(dest, path, 104)
        }
    }
}
