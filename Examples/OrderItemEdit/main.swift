import Foundation
import TeaQLCore
import TeaQLObjectReference
import TeaQLSQLite

struct OrderItem: TeaQLEntity {
  static let descriptor = EntityDescriptor(name: "OrderItem", table: "order_item", properties: [
    .init(name: "id", type: .int, isID: true),
    .init(name: "version", type: .int, isVersion: true),
    .init(name: "quantity", type: .int, isInt32: true),
  ])
  var id: Int64
  var version: Int64
  var quantity: Int32

  func toRecord() -> TeaQLRecord {
    ["id": .int(id), "version": .int(version), "quantity": .int(Int64(quantity))]
  }

  static func from(record: TeaQLRecord) throws -> Self {
    guard case .int(let id) = record["id"], case .int(let version) = record["version"],
      case .int(let units) = record["quantity"], let quantity = Int32(exactly: units)
    else { throw TeaQLError.execution("Order line has incomplete fields") }
    return Self(id: id, version: version, quantity: quantity)
  }
}

// This is the customer's editable representation of the line.
struct CartLine: Codable {
  let _secureDocRef: String
  var quantity: Int32
}

struct OrderDesk {
  let context: UserContext

  func seed() async throws {
    let item = OrderItem(id: 8172, version: 1, quantity: 1)
    _ = try await context.execute(Mutation(kind: .create, entity: OrderItem.descriptor,
      values: item.toRecord(), auditReason: "Open the demo order line"))
    // Two previous edits make the line's current version 3.
    for (version, units) in [(1, 3), (2, 2)] {
      try await save(OrderItem(id: item.id, version: Int64(version), quantity: Int32(units)))
    }
  }

  func load() async throws -> OrderItem {
    var query = SelectQuery(entity: OrderItem.descriptor)
    query.filter = .equal("id", .int(8172))
    query.comment = "Read the selected order line"
    query.purpose = "Show the current quantity to the customer"
    guard let record = try await context.execute(query).records.first else {
      throw TeaQLError.execution("Order line was not found")
    }
    return try OrderItem.from(record: record)
  }

  func save(_ item: OrderItem) async throws {
    guard item.id == 8172, item.quantity > 0 else {
      throw TeaQLError.execution("Select this order line and enter a positive quantity")
    }
    let result = try await context.execute(Mutation(kind: .update, entity: OrderItem.descriptor,
      id: .int(item.id), values: ["quantity": .int(Int64(item.quantity))],
      expectedVersion: item.version, auditReason: "Apply the requested order quantity"))
    guard result.affectedRows == 1 else { throw TeaQLError.execution("Reload the changed order line") }
  }
}

func configureDemoKey() throws {
  let name = "TEAQL_SECURE_DOC_REF_KEY"
  if ProcessInfo.processInfo.environment[name] == nil {
    var rng = SystemRandomNumberGenerator()
    let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
    guard setenv(name, Data(bytes).base64EncodedString(), 0) == 0 else {
      throw TeaQLError.execution("Could not configure the demo key")
    }
  }
}

func run() async throws {
  let args = CommandLine.arguments.dropFirst()
  let input = args.first ?? "5"
  guard args.count <= 1, input.utf8.allSatisfy({ (48...57).contains($0) }),
    let quantity = Int32(input), quantity > 0
  else { throw TeaQLError.execution("Usage: teaql-order-item-edit [positive quantity up to 2147483647]") }

  try configureDemoKey()
  let module = RuntimeModule(name: "orders", entities: [OrderItem.descriptor])
  let host = try TeaQLRuntime(modules: [module],
    loggingOptions: RuntimeLoggingOptions(environment: ["TEAQL_LOG_ENDPOINT": "stderr"]))
  let runtime = try ObjectReferenceRuntimeBuilder().enableObjectReferences().build(host)
  let database = try SQLiteDataService(path: ":memory:")
  let context = UserContext(runtime: runtime, actor: "order-desk", queryExecutor: database,
    mutationExecutor: database, requestPolicy: RequestPolicy { $0 }, querySQLLogEnabled: false,
    mutationSQLLogEnabled: false, runtimeTelemetry: NoopRuntimeTelemetry())
  try await context.ensureSchema(module)
  let store = OrderDesk(context: context)
  try await store.seed()

  let binding = try ProtectedEntityJSON(context)
  let loaded = try binding.write(try await store.load())
  print("Loaded: " + String(decoding: loaded, as: UTF8.self))

  var cart = try JSONDecoder().decode(CartLine.self, from: loaded)
  cart.quantity = quantity
  let submitted = try JSONEncoder().encode(cart)
  print("Submitted: " + String(decoding: submitted, as: UTF8.self))

  try await store.save(binding.read(OrderItem.self, from: submitted))
  let saved = try binding.write(try await store.load())
  print("Saved: " + String(decoding: saved, as: UTF8.self))
}

do {
  try await run()
} catch {
  FileHandle.standardError.write(Data(("\(error)\n").utf8))
  exit(1)
}
