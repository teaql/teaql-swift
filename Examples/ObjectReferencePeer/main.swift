import Foundation
import TeaQLCore
import TeaQLObjectReference

struct UnusedExecutor: QueryExecutor, MutationExecutor {
  func execute(_ request: QueryRequest) async throws -> QueryResult {
    throw TeaQLError.execution("unexpected query")
  }
  func execute(_ request: MutationRequest) async throws -> MutationResult {
    throw TeaQLError.execution("unexpected save")
  }
}

struct OrderItem: TeaQLEntity {
  static let descriptor = EntityDescriptor(
    name: "OrderItem", table: "order_item",
    properties: [
      .init(name: "id", type: .int, isID: true),
      .init(name: "version", type: .int, isVersion: true),
      .init(name: "quantity", type: .int, isInt32: true),
    ])
  var id: Int64, version: Int64, quantity: Int32
  enum Keys: String, CodingKey { case id, version, quantity }
  init(id: Int64, version: Int64, quantity: Int32) {
    self.id = id
    self.version = version
    self.quantity = quantity
  }
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Keys.self)
    func number(_ key: Keys) throws -> Int64 {
      if let number = try? fields.decode(Int64.self, forKey: key) { return number }
      let text = try fields.decode(String.self, forKey: key)
      guard let number = Int64(text), String(number) == text else {
        throw ObjectReferenceError(.invalid)
      }
      return number
    }
    id = try number(.id)
    version = try number(.version)
    quantity = try fields.decode(Int32.self, forKey: .quantity)
  }
  func encode(to encoder: Encoder) throws {
    var fields = encoder.container(keyedBy: Keys.self)
    try fields.encode(String(id), forKey: .id)
    try fields.encode(String(version), forKey: .version)
    try fields.encode(quantity, forKey: .quantity)
  }
  func toRecord() -> TeaQLRecord {
    ["id": .int(id), "version": .int(version), "quantity": .int(Int64(quantity))]
  }
  static func from(record: TeaQLRecord) throws -> Self {
    guard case .int(let id) = record["id"], case .int(let version) = record["version"],
      case .int(let quantity) = record["quantity"], let n = Int32(exactly: quantity)
    else { throw ObjectReferenceError(.invalid) }
    return OrderItem(id: id, version: version, quantity: n)
  }
}

do {
  let argv = Array(CommandLine.arguments.dropFirst())
  let runtime = try ObjectReferenceRuntimeBuilder().enableObjectReferences().build()
  let context = UserContext(
    runtime: runtime, queryExecutor: UnusedExecutor(), mutationExecutor: UnusedExecutor(),
    requestPolicy: RequestPolicy { $0 }, runtimeTelemetry: NoopRuntimeTelemetry())
  let binding = try ProtectedEntityJSON(context)
  guard let operation = argv.first else { exit(1) }
  switch operation {
  case "issue":
    guard argv.count == 4, let id = Int64(argv[2]), let version = Int64(argv[3]) else { exit(1) }
    print(try context.protectObjectReference(argv[1], identity: ObjectIdentity(id, version)))
  case "restore":
    guard argv.count == 2, let ref = readLine() else { exit(1) }
    let id = try context.restoreObjectReference(ref, expectedType: argv[1])
    print("\(id.id) \(id.version)")
  case "write-json":
    let item = try JSONDecoder().decode(
      OrderItem.self, from: FileHandle.standardInput.readDataToEndOfFile())
    print(String(decoding: try binding.write(item), as: UTF8.self))
  case "read-json":
    let item = try binding.read(
      OrderItem.self, from: FileHandle.standardInput.readDataToEndOfFile())
    print(String(decoding: try JSONEncoder().encode(item), as: UTF8.self))
  default: exit(1)
  }
} catch let failure as ObjectReferenceError {
  FileHandle.standardError.write(Data((failure.code.rawValue + "\n").utf8))
  exit(2)
} catch {
  FileHandle.standardError.write(Data("Invalid input\n".utf8))
  exit(2)
}
