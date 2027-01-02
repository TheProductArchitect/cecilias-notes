#if DEBUG
import CoreData
import SwiftData

/// `-CNWriteCloudSchema`: writes every record type and field to CloudKit's
/// Development environment from an empty throwaway store, then quits.
/// Needed after any change to the models, before the schema is deployed to
/// Production in the CloudKit Console; TestFlight and App Store builds
/// cannot add to it themselves. `-CNWriteCloudSchema list` only prints it.
enum CloudSchemaTool {
    static func runIfRequested() {
        guard let i = CommandLine.arguments.firstIndex(of: "-CNWriteCloudSchema") else { return }
        let onlyList = CommandLine.arguments.dropFirst(i + 1).first == "list"
        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: CeciliasNotesSchemaV6.models) else {
            print("CN-SCHEMA no model"); exit(1)
        }
        for entity in model.entities.sorted(by: { ($0.name ?? "") < ($1.name ?? "") }) {
            let fields = entity.attributesByName.map { "\($0.key):\($0.value.attributeType.rawValue)\($0.value.allowsExternalBinaryDataStorage ? "x" : "")" }
                + entity.relationshipsByName.filter { !$0.value.isToMany }.map { "\($0.key):ref" }
            print("CN-SCHEMA CD_\(entity.name ?? "?") \(fields.sorted().joined(separator: " "))")
        }
        if onlyList { exit(0) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("schema-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = NSPersistentStoreDescription(url: folder.appendingPathComponent("schema.sqlite"))
            store.cloudKitContainerOptions = .init(containerIdentifier: "iCloud.app.ceciliasnotes")
            store.shouldAddStoreAsynchronously = false
            let container = NSPersistentCloudKitContainer(name: "schema", managedObjectModel: model)
            container.persistentStoreDescriptions = [store]
            var problem: Error?
            container.loadPersistentStores { _, error in problem = error }
            if let problem { throw problem }
            try container.initializeCloudKitSchema()
            print("CN-SCHEMA written")
            try? FileManager.default.removeItem(at: folder)
            exit(0)
        } catch {
            print("CN-SCHEMA failed: \(error)")
            try? FileManager.default.removeItem(at: folder)
            exit(1)
        }
    }
}
#endif
