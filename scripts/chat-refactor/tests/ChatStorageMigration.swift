// Run with scripts/chat-refactor/test-storage.sh against a disposable SQLite file.
// This measures the three page fetches and JSON parsing, excluding UI and domain rendering.
import CoreData
import Foundation

let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let url = base.appendingPathComponent("test-\(UUID()).sqlite")
let thread = UUID()
let date = Date()
let count = 50_000
var expected: [(UUID, Date)] = []
func open(_ version: String) throws -> NSPersistentStoreCoordinator {
  let model = NSManagedObjectModel(
    contentsOf: base.appendingPathComponent("SparkClient.momd/\(version).mom"))!
  for entity in model.entities { entity.managedObjectClassName = "NSManagedObject" }
  let pc = NSPersistentStoreCoordinator(managedObjectModel: model)
  try pc.addPersistentStore(
    ofType: NSSQLiteStoreType, configurationName: nil, at: url,
    options: [
      NSMigratePersistentStoresAutomaticallyOption: true,
      NSInferMappingModelAutomaticallyOption: true,
    ])
  return pc
}
func scan(_ pc: NSPersistentStoreCoordinator) throws {
  let ctx = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
  ctx.persistentStoreCoordinator = pc
  let q = NSFetchRequest<NSManagedObject>(entityName: "ChatMessageEntity")
  let total = try ctx.count(for: q)
  precondition(total == count)
  q.fetchLimit = 50
  q.sortDescriptors = [
    NSSortDescriptor(key: "createdAt", ascending: false),
    NSSortDescriptor(key: "clientMessageID", ascending: false),
  ]
  let b = NSFetchRequest<NSManagedObject>(entityName: "ChatMessageBlockEntity")
  let u = NSFetchRequest<NSManagedObject>(entityName: "ChatMessageUsageSummaryEntity")
  let pred = NSPredicate(
    format: "ownerAccountID == 1 AND threadID == %@ AND isTombstone == NO", thread as CVarArg)
  var seen = Set<UUID>()
  var last: UUID?
  var stamp: Date?
  var elapsed = [Double]()
  for page in 0..<50 {
    ctx.reset()
    let start = Date()
    if let id = last, let stamp {
      q.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
        pred,
        NSPredicate(
          format: "createdAt < %@ OR (createdAt == %@ AND clientMessageID < %@)", stamp as NSDate,
          stamp as NSDate, id as CVarArg),
      ])
    } else {
      q.predicate = pred
    }
    let rows = try ctx.fetch(q)
    let ids = rows.map { $0.value(forKey: "clientMessageID") as! UUID }
    last = ids.last
    stamp = rows.last!.value(forKey: "createdAt") as? Date
    precondition(ids.count == 50 && seen.isDisjoint(with: ids))
    precondition(ids == expected[(page * 50)..<(page * 50 + 50)].map { $0.0 })
    seen.formUnion(ids)
    b.predicate = NSPredicate(format: "ownerAccountID == 1 AND clientMessageID IN %@", ids)
    u.predicate = NSPredicate(format: "ownerAccountID == 1 AND messageID IN %@", ids)
    let blocks = try ctx.fetch(b)
    precondition(blocks.count == 50)
    for row in blocks {
      _ = try JSONSerialization.jsonObject(with: row.value(forKey: "payloadData") as! Data)
    }
    _ = try ctx.fetch(u)
    elapsed.append(Date().timeIntervalSince(start) * 1000)
  }
  print(
    "read 50 x 50, p50=\(elapsed.sorted()[25])ms p95=\(elapsed.sorted()[47])ms distinct=\(seen.count)"
  )
}
do {
  print("Generating 50,000 messages and 50,000 blocks in the original model")
  try autoreleasepool {
    let pc = try open("SparkClient")
    let ctx = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    ctx.persistentStoreCoordinator = pc
    let data = try JSONSerialization.data(withJSONObject: [
      "text": String(repeating: "a", count: 1024)
    ])
    let storedThread = NSEntityDescription.insertNewObject(forEntityName: "ChatThreadEntity", into: ctx)
    storedThread.setValue(thread, forKey: "id")
    storedThread.setValue(1, forKey: "ownerAccountID")
    storedThread.setValue(date, forKey: "createdAt")
    storedThread.setValue(date, forKey: "updatedAt")
    for i in 0..<count {
      let id = UUID()
      let stamp = date.addingTimeInterval(Double(i / 230))
      expected.append((id, stamp))
      for entity in ["ChatMessageEntity", "ChatMessageBlockEntity"] {
        let row = NSEntityDescription.insertNewObject(forEntityName: entity, into: ctx)
        row.setValue(UUID(), forKey: "id")
        row.setValue(1, forKey: "ownerAccountID")
        row.setValue(id, forKey: "clientMessageID")
        row.setValue(thread, forKey: "threadID")
        row.setValue(stamp, forKey: "createdAt")
        if entity == "ChatMessageBlockEntity" {
          row.setValue(stamp, forKey: "updatedAt")
          row.setValue(data, forKey: "payloadData")
        }
      }
      if i % 1000 == 999 {
        try ctx.save()
        ctx.reset()
      }
    }
    expected.sort { $0.1 == $1.1 ? $0.0.uuidString > $1.0.uuidString : $0.1 > $1.1 }
    try scan(pc)
    try pc.remove(pc.persistentStores.first!)
  }
  let start = Date()
  let newPC = try open("SparkClientChatV2")
  print("migration ms=\(Date().timeIntervalSince(start)*1000)")
  try scan(newPC)

  let ctx = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
  ctx.persistentStoreCoordinator = newPC
  let threads = NSFetchRequest<NSManagedObject>(entityName: "ChatThreadEntity")
  threads.predicate = NSPredicate(format: "ownerAccountID == 1 AND containsUserMessage == nil")
  let migrated = try ctx.fetch(threads)
  precondition(migrated.count == 1 && migrated[0].value(forKey: "id") as? UUID == thread)
  precondition(migrated[0].value(forKey: "syncSequence") == nil)
  let q = NSFetchRequest<NSManagedObject>(entityName: "ChatMessageEntity")
  q.fetchLimit = 50
  q.sortDescriptors = [
    NSSortDescriptor(key: "createdAt", ascending: true),
    NSSortDescriptor(key: "clientMessageID", ascending: true),
  ]
  // Reverse the direction from inside timestamp ties at the head, middle and tail.
  for index in [50, count / 2, count - 1] {
    let (id, stamp) = expected[index]
    q.predicate = NSPredicate(
      format: "ownerAccountID == 1 AND threadID == %@ AND isTombstone == NO AND "
        + "(createdAt > %@ OR (createdAt == %@ AND clientMessageID > %@))",
      thread as CVarArg, stamp as NSDate, stamp as NSDate, id as CVarArg)
    let rows = try ctx.fetch(q)
    let ids = rows.map { $0.value(forKey: "clientMessageID") as! UUID }
    precondition(ids == expected[(index - 50)..<index].reversed().map { $0.0 })
    precondition(rows.allSatisfy { $0.value(forKey: "syncSequence") == nil })
  }
  print("PASS deep forward seeks, migration markers and sequence defaults")
} catch {
  print("ERROR \(error)")
  exit(1)
}
