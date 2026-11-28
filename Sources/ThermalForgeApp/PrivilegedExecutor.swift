//
//  PrivilegedExecutor.swift
//  ThermalForge
//
//  Sends fan commands to the privileged daemon via Unix socket.
//
//  Performance fix (PR #16):
//  Fan commands are sent on a background serial queue with latest-wins coalescing.
//  This prevents the profile-switch freeze caused by blocking Unix socket round-trips
//  on the main thread at 100ms poll rate (10 commands/s during a ramp).
//
//  The coalescer drops intermediate commands: if setRPM(3000) is queued and
//  setRPM(3100) arrives before the first has been sent, only 3100 is sent.
//  This is safe because fan speed is stateless — the daemon applies the latest value.
//

import Foundation
import ThermalForgeCore

final class PrivilegedExecutor: @unchecked Sendable {
    private let client = DaemonClient()

    /// Serial queue for all daemon I/O — never blocks the main thread.
    private let queue = DispatchQueue(
        label: "com.thermalforge.executor",
        qos: .utility
    )

    /// Latest pending command for coalescing. Protected by `queue`.
    private var pendingCommand: FanCommand? = nil
    private var workItem: DispatchWorkItem? = nil

    /// Send a fan command asynchronously with latest-wins coalescing.
    /// All commands are dispatched on the background executor queue — never blocks the caller.
    func execute(_ command: FanCommand) throws {
        switch command {
        case .resetAuto, .setMax:
            // Safety-critical: dispatch immediately, cancel any pending RPM command.
            // Fully async — no queue.sync — so the caller (often a @MainActor Task or
            // the monitor's dispatch queue) is never blocked by the 5s socket timeout.
            queue.async { [self] in
                self.workItem?.cancel()
                self.workItem = nil
                self.pendingCommand = nil
                do {
                    try self.client.execute(command)
                } catch {
                    TFLogger.shared.error("Executor: \(command) failed: \(error)")
                }
            }

        case .setRPM:
            // Coalesce: cancel any queued RPM command, replace with latest
            queue.async { [self] in
                self.workItem?.cancel()
                let item = DispatchWorkItem { [self] in
                    do {
                        try self.client.execute(command)
                    } catch {
                        TFLogger.shared.error("Executor: \(command) failed: \(error)")
                    }
                    self.pendingCommand = nil
                }
                self.workItem = item
                self.pendingCommand = command
                // Small delay lets rapid successive commands collapse into one send
                self.queue.asyncAfter(deadline: .now() + 0.05, execute: item)
            }
        }
    }

    var isDaemonRunning: Bool {
        ThermalForgeDaemon.isRunning
    }
}
