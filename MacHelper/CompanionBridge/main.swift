import Darwin
import Foundation

private func run() {
    guard let caller = CompanionBridgeCaller.nativeMessaging(CommandLine.arguments) else { return }
    signal(SIGPIPE, SIG_IGN)
    do {
        try CompanionBridgeWire.nonblocking(STDIN_FILENO)
        try CompanionBridgeWire.nonblocking(STDOUT_FILENO)
        let bytes = try CompanionBridgeWire.readFrame(from: STDIN_FILENO, until: .now() + .seconds(10))
        let request: CompanionBridgeRequest
        do {
            request = try CompanionBridgeRequest(json: CompanionBridgeWire.object(bytes))
        } catch {
            write(CompanionBridgeFailure.invalid.response)
            return
        }
        let client = CompanionBrokerClient(disconnectDescriptor: STDIN_FILENO)
        do {
            let descriptor = try client.open(request, as: caller)
            defer { Darwin.close(descriptor) }
            if request.operation == .watchRemoval {
                try relayRemoval(from: descriptor)
                return
            }
            var deadline: DispatchTime?
            repeat {
                let reply = try client.readReply(for: request, from: descriptor, deadline: deadline)
                try CompanionBridgeWire.writeFrame(reply, to: STDOUT_FILENO, until: .now() + .seconds(2),
                                                   disconnect: STDIN_FILENO)
                guard request.operation == .watchStatus,
                      (try CompanionBridgeWire.object(reply))["type"] as? String == "status" else { return }
                // Once the next status frame is readable, bound assembly. A
                // dormant subscription waits without requiring heartbeats.
                try CompanionBridgeWire.wait(descriptor, events: Int16(POLLIN), until: nil, disconnect: STDIN_FILENO)
                deadline = .now() + .seconds(3)
            } while true
        } catch CompanionBridgeFailure.disconnected {
            return
        } catch {
            if request.operation != .watchStatus {
                write(((error as? CompanionBridgeFailure) ?? .unavailable).response)
            }
        }
    } catch CompanionBridgeFailure.invalid {
        write(CompanionBridgeFailure.invalid.response)
    } catch {
        // stdout is exclusively for browser responses. Connection or framing
        // failures never log requests, payloads, or results.
    }
}

private func relayRemoval(from broker: Int32) throws {
    let ready = try CompanionBridgeWire.readFrame(from: broker, until: .now() + .seconds(3), limit: 256,
                                                  disconnect: STDIN_FILENO)
    guard try JSONDecoder().decode([String: String].self, from: ready) == ["type": "removalReady"] else {
        throw CompanionBridgeFailure.unavailable
    }
    try CompanionBridgeWire.writeFrame(ready, to: STDOUT_FILENO, until: .now() + .seconds(2), disconnect: STDIN_FILENO)
    try CompanionBridgeWire.wait(broker, events: Int16(POLLIN), until: nil, disconnect: STDIN_FILENO)
    let frame = try CompanionBridgeWire.readFrame(from: broker, until: .now() + .seconds(2), limit: 256,
                                                  disconnect: STDIN_FILENO)
    let message = try JSONDecoder().decode([String: String].self, from: frame)
    guard message.count == 2, message["type"] == "uninstallSelf", let requestID = message["requestID"],
          UUID(uuidString: requestID)?.uuidString.lowercased() == requestID else { throw CompanionBridgeFailure.invalid }
    try CompanionBridgeWire.writeFrame(frame, to: STDOUT_FILENO, until: .now() + .seconds(2), disconnect: STDIN_FILENO)

    // The extension acknowledges before calling the browser API. Chromium can
    // destroy the extension immediately when it calls uninstallSelf().
    let deadline = DispatchTime.now() + .seconds(3)
    let result = try CompanionBridgeWire.readFrame(from: STDIN_FILENO, until: deadline, limit: 256, disconnect: broker)
    let receipt = try JSONDecoder().decode([String: String].self, from: result)
    guard receipt.count == 3, receipt["type"] == "uninstallResult", receipt["requestID"] == requestID,
          let status = receipt["status"], status == "failed" || status == "accepted"
    else { throw CompanionBridgeFailure.invalid }
    try CompanionBridgeWire.writeFrame(result, to: broker, until: deadline, disconnect: nil)
    if status == "failed" { return }

    let commit = try CompanionBridgeWire.readFrame(from: broker, until: deadline, limit: 256, disconnect: STDIN_FILENO)
    guard try JSONDecoder().decode([String: String].self, from: commit) == ["type": "confirmUninstallSelf", "requestID": requestID]
    else { throw CompanionBridgeFailure.invalid }
    try CompanionBridgeWire.writeFrame(commit, to: STDOUT_FILENO, until: deadline, disconnect: STDIN_FILENO)
    let delivered = try JSONEncoder().encode(["type": "uninstallDispatched", "requestID": requestID])
    try CompanionBridgeWire.writeFrame(delivered, to: broker, until: deadline, disconnect: nil)
    // Self-uninstall normally destroys the browser port. A reported failure,
    // malformed/truncated reply or timeout must never look like that clean EOF.
    do {
        _ = try CompanionBridgeWire.readFrame(from: STDIN_FILENO, until: deadline, limit: 256,
                                              disconnect: broker, emptyEOF: .disconnected)
    } catch CompanionBridgeFailure.disconnected {
        return
    } catch {
        // All other input outcomes require manual removal.
    }
    let failure = try JSONEncoder().encode(["type": "uninstallResult", "requestID": requestID, "status": "failed"])
    try CompanionBridgeWire.writeFrame(failure, to: broker, until: .now() + .seconds(1), disconnect: nil)
}

private func write(_ response: [String: Any]) {
    guard let bytes = try? JSONSerialization.data(withJSONObject: response) else { return }
    try? CompanionBridgeWire.writeFrame(bytes, to: STDOUT_FILENO, until: .now() + .seconds(2), disconnect: STDIN_FILENO)
}

run()
