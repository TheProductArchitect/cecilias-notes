import PencilKit
import SwiftData
import XCTest
@testable import CeciliasNotes

/// What happens to notes when the device's storage is full. Needs a small
/// real disk: `.verify/tools/chaos.sh` mounts one at /tmp/cn-chaos-disk.
final class ChaosStorageTests: XCTestCase {
    private let disk = URL(fileURLWithPath: "/tmp/cn-chaos-disk")
    private var filler: URL { disk.appendingPathComponent("filler") }

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: disk.appendingPathComponent("READY").path), "no chaos disk")
        try? FileManager.default.removeItem(at: filler)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: filler) }

    /// Writes until not one more block fits.
    private func fillDisk() {
        FileManager.default.createFile(atPath: filler.path, contents: nil)
        let fd = Darwin.open(filler.path, O_WRONLY | O_APPEND)
        defer { Darwin.close(fd) }
        for size in [1 << 20, 1 << 16, 4096, 512] {
            let block = [UInt8](repeating: 1, count: size)
            while write(fd, block, size) == size {}
        }
        fsync(fd)
    }

    private func store(_ url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CeciliasNotesSchemaV6.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
    }

    @MainActor func test_openingAndSaving_onAFullDisk() throws {
        let dir = disk.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("t.sqlite")
        let id: UUID = try autoreleasepool {
            let ctx = ModelContext(try store(url))
            let n = Notebook(title: "keep me", subjectId: nil, coverColorHex: "#000000")
            ctx.insert(n); try ctx.save()
            return n.id
        }
        ModelContainer.truncateWALIfPresent(at: url)
        fillDisk()
        do {
            let container = try store(url)
            let ctx = ModelContext(container)
            let found = try ctx.fetch(FetchDescriptor<Notebook>())
            print("CN-CHAOS full disk, open: OK, notebooks \(found.count)")
            found.first?.title = String(repeating: "x", count: 200_000)
            do { try ctx.save(); print("CN-CHAOS full disk, save: OK?!") }
            catch { print("CN-CHAOS full disk, save throws: \((error as NSError).domain) \((error as NSError).code)") }
            try FileManager.default.removeItem(at: filler)
            do { try ctx.save(); print("CN-CHAOS after freeing space, save: OK") }
            catch { print("CN-CHAOS after freeing space, save still throws \(error)") }
        } catch {
            print("CN-CHAOS full disk, OPEN FAILS: \(error) | \((error as NSError).userInfo)")
            try? FileManager.default.removeItem(at: filler)
        }
        let again = try ModelContext(store(url)).fetch(FetchDescriptor<Notebook>())
        XCTAssertEqual(again.map(\.id), [id])
    }

    // MARK: - Libraries that won't open

    @MainActor private func makeLibrary() throws -> (dir: URL, url: URL, id: UUID) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chaos-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("t.sqlite")
        let id: UUID = try autoreleasepool {
            let ctx = ModelContext(try store(url))
            let n = Notebook(title: "keep me", subjectId: nil, coverColorHex: "#000000")
            ctx.insert(n); try ctx.save()
            return n.id
        }
        ModelContainer.truncateWALIfPresent(at: url)
        return (dir, url, id)
    }

    /// A device that hasn't been unlocked since it was switched on.
    @MainActor func test_lockedLibrary_isLeftAlone() throws {
        let lib = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: lib.dir) }
        let schema = Schema(versionedSchema: CeciliasNotesSchemaV6.self)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lib.url.path)
        XCTAssertThrowsError(try StoreRecovery.open(lib.url, schema: schema)) { XCTAssertEqual($0 as? StorageProblem, .unavailable) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lib.url.path)
        let found = try ModelContext(StoreRecovery.open(lib.url, schema: schema)).fetch(FetchDescriptor<Notebook>())
        XCTAssertEqual(found.map(\.id), [lib.id])
    }

    /// Garbage where the library was: the app starts, and the file is kept.
    @MainActor func test_damagedLibrary_isKept() throws {
        let lib = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: lib.dir) }
        let garbage = Data((0..<8192).map { _ in UInt8.random(in: 0...255) })
        try garbage.write(to: lib.url)
        let container = try StoreRecovery.open(lib.url, schema: Schema(versionedSchema: CeciliasNotesSchemaV6.self))
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Notebook>()).count, 0)
        let kept = FileManager.default.enumerator(at: lib.dir.appendingPathComponent("Kept"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent == "t.sqlite" }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept)), garbage)
    }

    /// Another iCloud account replaces the notes: a copy is kept first.
    @MainActor func test_changedICloudAccount_keepsACopy() throws {
        let lib = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: lib.dir) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "chaos-\(UUID())"))
        let copies = lib.dir.appendingPathComponent("AccountCopies")
        StoreRecovery.keepCopyIfAccountChanged(lib.url, defaults: defaults, account: "a" as NSString)
        StoreRecovery.keepCopyIfAccountChanged(lib.url, defaults: defaults, account: "a" as NSString)
        StoreRecovery.keepCopyIfAccountChanged(lib.url, defaults: defaults, account: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copies.path), "same account")
        StoreRecovery.keepCopyIfAccountChanged(lib.url, defaults: defaults, account: "b" as NSString)
        let copy = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: copies, includingPropertiesForKeys: nil).first)
        let found = try ModelContext(store(copy.appendingPathComponent("t.sqlite"))).fetch(FetchDescriptor<Notebook>())
        XCTAssertEqual(found.map(\.id), [lib.id])
    }

    /// Old files no note uses are cleared, but not while a library that was
    /// set aside or copied may need them.
    @MainActor func test_keptLibrary_keepsItsFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chaos-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        MediaStorage.ensureDirectoriesExist()
        let files = [MediaStorage.url(for: .audio, id: UUID()), MediaStorage.url(for: .images, id: UUID(), fileExtension: "jpg"), MediaStorage.url(forPDF: UUID())]
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        for file in files {
            try Data([1]).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: file.path)
        }
        func left() -> Int { files.filter { FileManager.default.fileExists(atPath: $0.path) }.count }
        let context = ModelContext(try store(dir.appendingPathComponent("t.sqlite")))
        for folder in ["Kept", "AccountCopies"] {
            let kept = dir.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: kept.appendingPathComponent("1"), withIntermediateDirectories: true)
            MediaStorage.purgeAllOrphans(context: context, library: dir)
            XCTAssertEqual(left(), 3, folder)
            try FileManager.default.removeItem(at: kept)
        }
        MediaStorage.purgeAllOrphans(context: context, library: dir)
        XCTAssertEqual(left(), 0)
    }

    /// A stroke every 0.3 s without a pause must still be saved along the way.
    @MainActor func test_continuousWriting_isSavedWithinFiveSeconds() {
        var unsavedSince = 0.0, now = 0.0, longest = 0.0
        while now < 60 {
            let due = now + ContinuousCanvasView.Coordinator.saveDelay(unsavedFor: now - unsavedSince)
            now += 0.3
            if due <= now { longest = max(longest, due - unsavedSince); unsavedSince = now }
        }
        XCTAssertGreaterThan(longest, 0, "never saved")
        XCTAssertLessThanOrEqual(longest, 5.01)
    }

    /// The remembered subject was deleted on another device.
    @MainActor func test_libraryOpens_whenTheLastSubjectIsGone() throws {
        let key = "library.lastSelectedContext", old = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        UserDefaults.standard.set("subject:\(UUID().uuidString)", forKey: key)
        let storage = StorageService(container: try ModelContainer.ceciliasNotesTestContainer())
        let subject = Subject(name: "S", colorHex: "#000000"); storage.context.insert(subject)
        let notebook = Notebook(title: "N", subjectId: subject.id, coverColorHex: "#000000"); notebook.subject = subject
        storage.context.insert(notebook); try storage.context.save()
        XCTAssertEqual(LibraryViewModel(storage: storage).notebooks.count, 1)
    }

    // MARK: - For ChaosUITests (run by chaos.sh)

    /// A notebook of 30 pages, each with a large photo and ink.
    @MainActor func test_writePhotoLibrary() throws {
        let root = URL(fileURLWithPath: "/tmp/cn-chaos/photos")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: "/tmp/cn-chaos/enabled"), "chaos run only")
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func photo(_ size: CGSize) -> Data {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { c in
                for i in 0..<400 {
                    UIColor(hue: CGFloat(i % 37) / 37, saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
                    c.fill(CGRect(x: CGFloat((i * 733) % Int(size.width)), y: CGFloat((i * 397) % Int(size.height)), width: 500, height: 400))
                }
            }
        }
        // As the picker stores them (4096 px), and as shared photos arrive (48 MP).
        let picked = photo(CGSize(width: 4096, height: 3072)), shared = photo(CGSize(width: 8064, height: 6048))
        let ctx = ModelContext(try store(root.appendingPathComponent("ceciliasnotes.sqlite")))
        let subject = Subject(name: "Chaos", colorHex: "#336699"); ctx.insert(subject)
        let n = Notebook(title: "Photos", subjectId: subject.id, coverColorHex: "#336699"); n.subject = subject; ctx.insert(n)
        for i in 1...30 {
            let page = Page(notebookId: n.id, pageNumber: i, pageSize: .a4, backgroundTemplate: .blank)
            page.notebook = n; ctx.insert(page)
            let big = i % 3 == 0
            let e = PageElement(pageId: page.id, notebookId: n.id, kind: .image, normalizedX: 0.1, normalizedY: 0.2, normalizedWidth: 0.8, normalizedHeight: 0.4)
            let c = ImageContent(filename: "\(UUID()).jpg", fileFormat: "jpg", originalPixelWidth: big ? 8064 : 4096, originalPixelHeight: big ? 6048 : 3072, imageData: big ? shared : picked)
            e.imageContent = c; ctx.insert(e)
        }
        n.totalPageCount = 30
        try ctx.save()
    }

    /// After `test_killedWhileWriting`: everything drawn more than 3 s before
    /// a kill must be there, and the library must be sound.
    @MainActor func test_checkKilledLibrary() throws {
        let root = URL(fileURLWithPath: "/tmp/cn-chaos/killed")
        let expected = try? String(contentsOf: root.appendingPathComponent("expected"), encoding: .utf8)
        try XCTSkipIf(expected == nil, "chaos run only")
        let ctx = ModelContext(try store(root.appendingPathComponent("ceciliasnotes.sqlite")))
        let books = try ctx.fetch(FetchDescriptor<Notebook>())
        let strokes = try ctx.fetch(FetchDescriptor<StrokeContent>()).map { (try? PKDrawing(data: $0.strokeData).strokes.count) ?? 0 }
        print("CN-CHAOS killed library: notebooks \(books.count), strokes \(strokes.reduce(0, +)), certain \(expected!)")
        XCTAssertEqual(books.count, 1)
        XCTAssertGreaterThanOrEqual(strokes.reduce(0, +), Int(expected!)!)
    }
}
