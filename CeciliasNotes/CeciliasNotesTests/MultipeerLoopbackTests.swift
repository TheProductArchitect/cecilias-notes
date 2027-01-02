import CryptoKit
import MultipeerConnectivity
import SwiftData
import XCTest
@testable import CeciliasNotes

/// Two devices in one process: real sender-side payload builders feed
/// the receiver's handlers directly, so the whole auth gauntlet
/// (pairing key, HMAC, replay window, nonce de-dupe, routing) runs
/// without a radio. Covers BOTH receive lanes — every device runs an
/// advertiser (`MultipeerSyncService.handlePayload`) and a browser
/// (`MultipeerSendService.handleIncoming`), and which one carries a
/// payload depends on who invited whom (MULTIPEER_SYNC_PROTOCOL.md,
/// "Lane symmetry").
@MainActor
final class MultipeerLoopbackTests: XCTestCase {

    private var peer: MCPeerID!
    private var key: SymmetricKey!
    private var observers: [NSObjectProtocol] = []

    private var sync: MultipeerSyncService { .shared }
    private var send: MultipeerSendService { .shared }

    override func setUp() async throws {
        peer = MCPeerID(displayName: "Loopback-\(UUID().uuidString.prefix(8))")
        key = SymmetricKey(size: .bits256)
    }

    override func tearDown() async throws {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        MultipeerPairingStore.forget(peerName: peer.displayName)
        sync.cancelPairing()
    }

    // MARK: - Helpers

    private func pair() { MultipeerPairingStore.store(key: key, forPeerName: peer.displayName) }

    /// `[4B BE header len][header JSON][32B HMAC(header||body)][body]`
    private func envelope(
        type: String,
        body: Data = Data("{}".utf8),
        key signingKey: SymmetricKey? = nil,
        timestamp: Int = Int(Date().timeIntervalSince1970),
        extra: [String: Any] = [:]
    ) -> Data {
        var header: [String: Any] = [
            "type": type,
            "timestamp": timestamp,
            "nonce": Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
        ]
        header.merge(extra) { _, new in new }
        let headerData = try! JSONSerialization.data(withJSONObject: header)
        let tag = Data(HMAC<SHA256>.authenticationCode(for: headerData + body, using: signingKey ?? key))
        var lenBE = UInt32(headerData.count).bigEndian
        return Data(bytes: &lenBE, count: 4) + headerData + tag + body
    }

    private func hintBody(_ id: UUID) -> Data {
        try! JSONEncoder().encode(["notebookId": id.uuidString])
    }

    /// Counts posts of `name` (optionally filtered by notebookId).
    private func counter(_ name: Notification.Name, notebookId: UUID) -> () -> Int {
        // Posts happen synchronously on the main thread inside the
        // handler under test, so the box is never touched concurrently.
        final class Box: @unchecked Sendable { var n = 0 }
        let box = Box()
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            if note.userInfo?["notebookId"] as? UUID == notebookId { box.n += 1 }
        })
        return { box.n }
    }

    private var syncErrorText: String? {
        if case .error(let msg) = sync.status { return msg }
        return nil
    }

    /// A file that cleared auth is received, with or without iCloud.
    private func assertFileAccepted(file: StaticString = #filePath, line: UInt = #line) async {
        await sync.lastInboxWrite?.value
        switch sync.status {
        case .received(let name, _):
            XCTAssertEqual(name, peer.displayName, file: file, line: line)
        default:
            XCTFail("file was not accepted: \(sync.status)", file: file, line: line)
        }
    }

    // MARK: - Advertiser lane (MultipeerSyncService)

    func test_advertiser_file_fromPairedPeer_isAccepted() async throws {
        pair()
        let payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "\(UUID().uuidString).inkbook", body: Data("{}".utf8), key: key))
        sync.handlePayload(payload, from: peer)
        await assertFileAccepted()
    }

    func test_advertiser_file_fromUnpairedPeer_isRejected() throws {
        let payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "x.inkbook", body: Data("{}".utf8), key: key))
        sync.handlePayload(payload, from: peer)
        XCTAssertTrue(syncErrorText?.contains("Unpaired") == true, "\(sync.status)")
    }

    func test_advertiser_file_tamperedBody_isRejected() throws {
        pair()
        var payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "x.inkbook", body: Data("{\"a\":1}".utf8), key: key))
        payload[payload.count - 2] ^= 0xFF
        sync.handlePayload(payload, from: peer)
        XCTAssertTrue(syncErrorText?.contains("HMAC mismatch") == true, "\(sync.status)")
    }

    func test_advertiser_file_wrongKey_isRejected() throws {
        pair()
        let payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "x.inkbook", body: Data("{}".utf8), key: SymmetricKey(size: .bits256)))
        sync.handlePayload(payload, from: peer)
        XCTAssertTrue(syncErrorText?.contains("HMAC mismatch") == true, "\(sync.status)")
    }

    func test_advertiser_replayedPayload_isRejected() async throws {
        pair()
        let payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "\(UUID().uuidString).inkbook", body: Data("{}".utf8), key: key))
        sync.handlePayload(payload, from: peer)
        await assertFileAccepted()
        sync.handlePayload(payload, from: peer)
        XCTAssertTrue(syncErrorText?.contains("Replay detected") == true, "\(sync.status)")
    }

    func test_advertiser_stalePayload_isRejected() {
        pair()
        let payload = envelope(type: "file", timestamp: Int(Date().timeIntervalSince1970) - 600,
                               extra: ["filename": "x.inkbook"])
        sync.handlePayload(payload, from: peer)
        XCTAssertTrue(syncErrorText?.contains("Stale payload") == true, "\(sync.status)")
    }

    func test_advertiser_truncatedPayload_isRejectedWithoutCrash() {
        sync.handlePayload(Data([0, 0, 0, 200]) + Data(repeating: 1, count: 40), from: peer)
        XCTAssertTrue(syncErrorText?.contains("Malformed") == true, "\(sync.status)")
        sync.handlePayload(Data([1, 2, 3]), from: peer)
        XCTAssertTrue(syncErrorText?.contains("too small") == true, "\(sync.status)")
    }

    func test_advertiser_notebookChanged_postsHint() {
        pair()
        let id = UUID()
        let count = counter(MultipeerNotebookHint.changedNotification, notebookId: id)
        sync.handlePayload(envelope(type: "notebook-changed", body: hintBody(id)), from: peer)
        XCTAssertEqual(count(), 1)
    }

    func test_advertiser_notebookChanged_wrongKey_isDropped() {
        pair()
        let id = UUID()
        let count = counter(MultipeerNotebookHint.changedNotification, notebookId: id)
        sync.handlePayload(envelope(type: "notebook-changed", body: hintBody(id),
                                    key: SymmetricKey(size: .bits256)), from: peer)
        XCTAssertEqual(count(), 0)
    }

    func test_advertiser_liveInk_postsOverlay() throws {
        pair()
        let id = UUID()
        let count = counter(MultipeerLiveInk.receivedNotification, notebookId: id)
        let payload = try XCTUnwrap(MultipeerLiveInk.buildPayload(
            notebookId: id, pageId: UUID(), seq: 1, drawingData: Data([1, 2, 3]), key: key))
        sync.handlePayload(payload, from: peer)
        XCTAssertEqual(count(), 1)
    }

    func test_advertiser_unknownType_isIgnoredQuietly() {
        pair()
        sync.cancelPairing()
        let before = sync.status
        sync.handlePayload(envelope(type: "from-the-future-v9"), from: peer)
        XCTAssertEqual(sync.status, before, "unknown types must not paint an error")
    }

    // MARK: - Pairing by code (advertiser lane)

    private func pairingHello(code: String) -> Data {
        let k = MultipeerPairingStore.derivedKey(
            fromCode: code,
            localPeerName: sync.localPeerId.displayName,
            remotePeerName: peer.displayName)
        return envelope(type: "pairing-hello", key: k)
    }

    func test_pairing_correctCode_storesKeyAndClosesWindow() {
        let code = sync.beginPairing()
        sync.handlePayload(pairingHello(code: code), from: peer)
        XCTAssertNotNil(MultipeerPairingStore.sharedKey(forPeerName: peer.displayName))
        XCTAssertEqual(sync.status, .connected(peerName: peer.displayName))
        // Window closed: a second hello with the same code is refused.
        let other = MCPeerID(displayName: "Loopback-attacker-\(UUID().uuidString.prefix(4))")
        defer { MultipeerPairingStore.forget(peerName: other.displayName) }
        let k = MultipeerPairingStore.derivedKey(fromCode: code,
            localPeerName: sync.localPeerId.displayName, remotePeerName: other.displayName)
        sync.handlePayload(envelope(type: "pairing-hello", key: k), from: other)
        XCTAssertNil(MultipeerPairingStore.sharedKey(forPeerName: other.displayName))
    }

    func test_pairing_wrongCode_isRejected() {
        let code = sync.beginPairing()
        let wrong = code == "000000" ? "111111" : "000000"
        sync.handlePayload(pairingHello(code: wrong), from: peer)
        XCTAssertNil(MultipeerPairingStore.sharedKey(forPeerName: peer.displayName))
        XCTAssertTrue(syncErrorText?.contains("Wrong pairing code") == true, "\(sync.status)")
    }

    func test_pairing_fiveWrongCodes_closesWindow() {
        let code = sync.beginPairing()
        let wrong = code == "000000" ? "111111" : "000000"
        for _ in 0..<5 { sync.handlePayload(pairingHello(code: wrong), from: peer) }
        XCTAssertTrue(syncErrorText?.contains("pairing closed") == true, "\(sync.status)")
        // Even the right code no longer works.
        sync.handlePayload(pairingHello(code: code), from: peer)
        XCTAssertNil(MultipeerPairingStore.sharedKey(forPeerName: peer.displayName))
    }

    func test_pairing_withoutWindow_isRejected() {
        sync.cancelPairing()
        sync.handlePayload(pairingHello(code: "123456"), from: peer)
        XCTAssertNil(MultipeerPairingStore.sharedKey(forPeerName: peer.displayName))
        XCTAssertTrue(syncErrorText?.contains("pairing mode isn't on") == true, "\(sync.status)")
    }

    // MARK: - Browser lane (MultipeerSendService)

    func test_browser_file_fromPairedPeer_isAccepted() async throws {
        pair()
        let payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "\(UUID().uuidString).ceciliabook", body: Data("{}".utf8), key: key))
        send.handleIncoming(payload, from: peer)
        await assertFileAccepted()
    }

    /// A notebook sent over the local network arrives without iCloud
    /// (simulators have none).
    func test_notebookArrives_withoutICloud() async throws {
        try XCTSkipIf(FileManager.default.ubiquityIdentityToken != nil, "signed in to iCloud")
        pair()
        let storage = StorageService.shared
        let title = "Sent \(UUID().uuidString.prefix(8))"
        let subject = Subject(name: "S", colorHex: "#000000"); storage.context.insert(subject)
        let notebook = Notebook(title: title, subjectId: subject.id, coverColorHex: "#000000"); notebook.subject = subject
        storage.context.insert(notebook)
        let page = Page(notebookId: notebook.id, pageNumber: 1, pageSize: .a4, backgroundTemplate: .blank)
        page.notebook = notebook; storage.context.insert(page)
        try storage.context.save()
        let exported = await NotebookArchiveIO.exportToFile(notebook)
        let body = try Data(contentsOf: XCTUnwrap(exported))
        func copies() -> Int { storage.fetchAllNotebooks().filter { $0.title.contains(title) }.count }
        let before = copies()
        let payload = try XCTUnwrap(MultipeerNotebookShare.buildFilePayload(
            filename: "\(notebook.id).ceciliabook", body: body, key: key))
        send.handleIncoming(payload, from: peer)
        await assertFileAccepted()
        for _ in 0..<50 where copies() == before { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(copies(), before + 1, "the notebook was received but never appeared")
    }

    func test_browser_notebookChanged_postsHint() {
        pair()
        let id = UUID()
        let count = counter(MultipeerNotebookHint.changedNotification, notebookId: id)
        send.handleIncoming(envelope(type: "notebook-changed", body: hintBody(id)), from: peer)
        XCTAssertEqual(count(), 1)
    }

    func test_browser_liveInk_postsOverlay() throws {
        pair()
        let id = UUID()
        let count = counter(MultipeerLiveInk.receivedNotification, notebookId: id)
        let payload = try XCTUnwrap(MultipeerLiveInk.buildPayload(
            notebookId: id, pageId: UUID(), seq: 7, drawingData: Data([9]), key: key))
        send.handleIncoming(payload, from: peer)
        XCTAssertEqual(count(), 1)
    }

    /// Lane symmetry for the replay defence: the advertiser lane rejects
    /// replayed / stale payloads of every type, so the browser lane must too.
    func test_browser_replayedLiveInk_isRejected() throws {
        pair()
        let id = UUID()
        let count = counter(MultipeerLiveInk.receivedNotification, notebookId: id)
        let payload = try XCTUnwrap(MultipeerLiveInk.buildPayload(
            notebookId: id, pageId: UUID(), seq: 1, drawingData: Data([1]), key: key))
        send.handleIncoming(payload, from: peer)
        send.handleIncoming(payload, from: peer)
        XCTAssertEqual(count(), 1, "a captured live-ink payload must not replay")
    }

    func test_browser_replayedNotebookChanged_isRejected() {
        pair()
        let id = UUID()
        let count = counter(MultipeerNotebookHint.changedNotification, notebookId: id)
        let payload = envelope(type: "notebook-changed", body: hintBody(id))
        send.handleIncoming(payload, from: peer)
        send.handleIncoming(payload, from: peer)
        XCTAssertEqual(count(), 1, "a captured hint must not replay")
    }

    func test_browser_staleNotebookChanged_isRejected() {
        pair()
        let id = UUID()
        let count = counter(MultipeerNotebookHint.changedNotification, notebookId: id)
        send.handleIncoming(envelope(type: "notebook-changed", body: hintBody(id),
                                     timestamp: Int(Date().timeIntervalSince1970) - 600), from: peer)
        XCTAssertEqual(count(), 0)
    }

    // MARK: - Discovery: never pair with self

    /// Browsers discover the advertiser in their own process, whose
    /// household hash always matches — this auto-paired every device with
    /// itself until discovery filtered on the per-launch instance id.
    func test_browser_ignoresOwnAdvertiser() async {
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "probe"),
                                             serviceType: MultipeerSyncService.serviceType)
        let selfPeer = MCPeerID(displayName: "Loopback-self-\(UUID().uuidString.prefix(6))")
        let otherPeer = MCPeerID(displayName: "Loopback-other-\(UUID().uuidString.prefix(6))")
        send.browser(browser, foundPeer: selfPeer, withDiscoveryInfo: [
            "app": "ceciliasnotes", "platform": "ios", "iid": MultipeerSyncService.instanceId])
        send.browser(browser, foundPeer: otherPeer, withDiscoveryInfo: [
            "app": "ceciliasnotes", "platform": "ios", "iid": UUID().uuidString])
        for _ in 0..<20 { await Task.yield() }
        let names = send.discoveredDevices.map(\.peer.displayName)
        XCTAssertFalse(names.contains(selfPeer.displayName), "own advertiser must be ignored")
        XCTAssertTrue(names.contains(otherPeer.displayName), "other devices must still be discovered")
    }

    func test_browser_unpairedPeer_isDropped() {
        let id = UUID()
        let count = counter(MultipeerNotebookHint.changedNotification, notebookId: id)
        send.handleIncoming(envelope(type: "notebook-changed", body: hintBody(id)), from: peer)
        XCTAssertEqual(count(), 0)
    }
}
