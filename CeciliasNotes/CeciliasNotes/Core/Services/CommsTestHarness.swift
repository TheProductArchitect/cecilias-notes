#if DEBUG
import CryptoKit
import Foundation
import MultipeerConnectivity

/// Real-radio device-to-device test driver (DEBUG builds only, inert
/// unless launched with the args below). Driven by Scripts/comms-e2e.sh,
/// which boots two simulators and launches the app on each with:
///
///   -CNCommsKey <64 hex chars>   shared pairing key (sims have no iCloud
///                                Keychain, so household auto-pair can't run)
///   -CNCommsRemote <name>        the other device's MCPeerID display name
///   -CNCommsTag <name>           this device's label in the event log
///   -CNCommsProbe YES            only log this device's peer name, then idle
///   -CNCommsLog <path>           log file override (Mac: keep it out of
///                                ~/Documents — the unsandboxed Debug Mac
///                                app shares the user's real home folder)
///
/// When the run ends, the harness forgets the test peer key and restores
/// the multipeer-enabled preference to what it was before. That matters
/// on the Mac, where the Debug app shares the `app.ceciliasnotes`
/// defaults domain and the login keychain with the user's real install.
///
/// Each side seeds the key for the remote peer, enables multipeer (which
/// starts both the advertiser and the browse/reconnect lane, exactly as a
/// paired user's app does at launch), then for ~60 s sends every message
/// type on every lane that has the remote connected. Everything sent and
/// received is appended as JSON lines to Documents/comms-e2e.jsonl, which
/// the script pulls with `simctl get_app_container` and asserts on.
@MainActor
enum CommsTestHarness {
    private static var observers: [NSObjectProtocol] = []
    private static var timer: Timer?
    private static var round = 0
    private static let rounds = 30
    private static var lastSnapshot = ""
    private static let enabledKey = "ceciliasnotes.multipeer.enabled"
    private static var priorEnabled: Any?
    private static var remotePeer: String?

    static func startIfRequested() {
        let d = UserDefaults.standard
        // Probe mode: report this device's peer display name (on iOS 16+
        // UIDevice.name is the generic model name without the
        // user-assigned-name entitlement) so the script can pair the two.
        if d.bool(forKey: "CNCommsProbe") {
            try? FileManager.default.removeItem(at: logURL)
            log("probe", ["local": MultipeerSyncService.shared.localPeerId.displayName])
            return
        }
        guard let hex = d.string(forKey: "CNCommsKey"),
              let remote = d.string(forKey: "CNCommsRemote"),
              let keyData = Data(hexString: hex), keyData.count == 32
        else { return }
        let tag = d.string(forKey: "CNCommsTag") ?? "device"
        let key = SymmetricKey(data: keyData)

        try? FileManager.default.removeItem(at: logURL)
        log("start", ["tag": tag, "remote": remote,
                      "local": MultipeerSyncService.shared.localPeerId.displayName])

        priorEnabled = d.object(forKey: enabledKey)
        remotePeer = remote
        MultipeerPairingStore.store(key: key, forPeerName: remote)
        MultipeerSyncService.shared.setEnabled(true)
        MultipeerSendService.shared.startBackgroundReconnect()

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: MultipeerNotebookHint.changedNotification,
                                        object: nil, queue: .main) { note in
            let id = (note.userInfo?["notebookId"] as? UUID)?.uuidString ?? "?"
            MainActor.assumeIsolated { log("recv.notebook-changed", ["notebookId": id]) }
        })
        observers.append(nc.addObserver(forName: MultipeerLiveInk.receivedNotification,
                                        object: nil, queue: .main) { note in
            let seq = note.userInfo?[MultipeerLiveInk.UserInfoKey.seq] as? UInt64 ?? 0
            let bytes = (note.userInfo?[MultipeerLiveInk.UserInfoKey.drawingData] as? Data)?.count ?? -1
            MainActor.assumeIsolated { log("recv.live-ink", ["seq": seq, "bytes": bytes]) }
        })

        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { tick(remote: remote, tag: tag, key: key) }
        }
    }

    private static func tick(remote: String, tag: String, key: SymmetricKey) {
        round += 1
        let sync = MultipeerSyncService.shared, send = MultipeerSendService.shared
        let snapshot = "adv=\(sync.connectedPeerNames) brw=\(send.connectedPeerNames) syncStatus=\(sync.status) sendStatus=\(send.status)"
        if snapshot != lastSnapshot {
            lastSnapshot = snapshot
            log("state", ["adv": sync.connectedPeerNames, "brw": send.connectedPeerNames,
                          "syncStatus": "\(sync.status)", "sendStatus": "\(send.status)"])
        }
        if round > rounds {
            timer?.invalidate()
            restore()
            log("done", ["rounds": rounds])
            return
        }

        // Every message type on every lane that has the remote. seq
        // encodes lane (1 = our advertiser session, 2 = our browser
        // session) so the receiver's log shows which lanes delivered.
        let lanes: [(Int, (Data) -> Bool)] = [
            (1, { sync.sendPayload($0, toPeerNamed: remote) }),
            (2, { send.sendPayload($0, toPeerNamed: remote) }),
        ]
        for (lane, sendOn) in lanes {
            let seq = UInt64(lane * 1000 + round)
            if let ink = MultipeerLiveInk.buildPayload(
                notebookId: tagId(tag), pageId: tagId(tag + ".page"),
                seq: seq, drawingData: Data(repeating: UInt8(lane), count: 512), key: key),
               sendOn(ink) {
                log("send.live-ink", ["lane": lane, "seq": seq])
            }
            if round % 5 == 0,
               let file = MultipeerNotebookShare.buildFilePayload(
                   filename: "\(UUID().uuidString).inkbook",
                   body: Data(#"{"title":"comms-e2e \#(tag)"}"#.utf8), key: key),
               sendOn(file) {
                log("send.file", ["lane": lane, "round": round])
            }
        }
        if round % 3 == 0, !(sync.connectedPeerNames + send.connectedPeerNames).isEmpty {
            MultipeerNotebookHint.broadcastNotebookChanged(notebookId: tagId(tag))
            log("send.notebook-changed", ["notebookId": tagId(tag).uuidString])
        }
        if case .received(let peer, let filename) = sync.status {
            log("recv.file", ["peer": peer, "filename": filename])
        } else if case .error(let msg) = sync.status, msg.contains("inbox unavailable") {
            // Simulator has no iCloud container: the file cleared auth and
            // reached the inbox write — count it as delivered.
            log("recv.file", ["note": "authenticated; sim has no iCloud inbox"])
        }
    }

    /// Undo every persistent change the run made.
    private static func restore() {
        if let remotePeer { MultipeerPairingStore.forget(peerName: remotePeer) }
        let wasOn = (priorEnabled as? Bool) ?? false
        MultipeerSyncService.shared.setEnabled(wasOn)
        if priorEnabled == nil {
            UserDefaults.standard.removeObject(forKey: enabledKey)
        } else {
            UserDefaults.standard.set(priorEnabled, forKey: enabledKey)
        }
    }

    /// Stable per-device UUID so each side can recognise the other's payloads.
    private static func tagId(_ s: String) -> UUID {
        let h = Array(SHA256.hash(data: Data(s.utf8)))
        return UUID(uuid: (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
                           h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]))
    }

    private static var logURL: URL {
        if let path = UserDefaults.standard.string(forKey: "CNCommsLog") {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("comms-e2e.jsonl")
    }

    private static func log(_ event: String, _ data: [String: Any]) {
        var obj = data
        obj["event"] = event
        obj["t"] = Date().timeIntervalSince1970
        guard JSONSerialization.isValidJSONObject(obj),
              let line = try? JSONSerialization.data(withJSONObject: obj) else { return }
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: logURL) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line + Data("\n".utf8))
        }
    }
}

private extension Data {
    init?(hexString: String) {
        var bytes = [UInt8]()
        var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2, limitedBy: hexString.endIndex) ?? hexString.endIndex
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        self.init(bytes)
    }
}
#endif
