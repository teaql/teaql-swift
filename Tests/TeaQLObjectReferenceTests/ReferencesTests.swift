import Foundation
import TeaQLCore
import XCTest

@testable import TeaQLObjectReference

private struct Unused: QueryExecutor, MutationExecutor {
  func execute(_ request: QueryRequest) async throws -> QueryResult {
    throw TeaQLError.execution("unexpected query")
  }
  func execute(_ request: MutationRequest) async throws -> MutationResult {
    throw TeaQLError.execution("unexpected write")
  }
}
private struct Source: TeaQLMutationRootedEntity {
  static let descriptor = EntityDescriptor(
    name: "OrderItem", table: "order_item",
    properties: [
      .init(name: "id", type: .int, isID: true),
      .init(name: "version", type: .int, isVersion: true),
      .init(name: "quantity", type: .int),
      .init(name: "children", type: .int, isRelation: true, referencedEntity: "OrderItem"),
      .init(name: "parent", type: .int, isRelation: true, referencedEntity: "OrderItem"),
    ])
  var id: Int64 = 0, version: Int64 = 0, quantity: Int? = nil
  var hasId = true, hasVersion = true
  var children: [Source]? = nil
  var parent: Int64? = nil
  var teaqlEntityRoot = EntityRoot()
  var teaqlEntityKey: EntityKey { EntityKey(entity: "OrderItem", id: .int(id)) }
  enum Keys: String, CodingKey { case id, version, quantity, children, parent }
  init(_ id: Int64, _ version: Int64) {
    self.id = id
    self.version = version
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    hasId = c.contains(.id)
    hasVersion = c.contains(.version)
    id = try c.decodeIfPresent(Int64.self, forKey: .id) ?? 0
    version = try c.decodeIfPresent(Int64.self, forKey: .version) ?? 0
    quantity = try c.decodeIfPresent(Int.self, forKey: .quantity)
    children = try c.decodeIfPresent([Source].self, forKey: .children)
    parent = try c.decodeIfPresent(Int64.self, forKey: .parent)
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: Keys.self)
    if hasId { try c.encode(id, forKey: .id) }
    if hasVersion { try c.encode(version, forKey: .version) }
    try c.encodeIfPresent(quantity, forKey: .quantity)
    try c.encodeIfPresent(children, forKey: .children)
    try c.encodeIfPresent(parent, forKey: .parent)
  }
  func toRecord() -> TeaQLRecord { ["id": .int(id), "version": .int(version)] }
  static func from(record: TeaQLRecord) throws -> Self {
    guard case .int(let id) = record["id"], case .int(let version) = record["version"] else {
      throw ObjectReferenceError(.invalid)
    }
    return Self(id, version)
  }
}
private final class StubCodec: ObjectReferenceCodec, @unchecked Sendable {
  let lock = NSLock()
  private(set) var calls = 0
  func protect(_ context: UserContext, type: String, identity: any ObjectReferenceIdentity) throws
    -> String
  {
    guard context.actor == "actor", type == "order_item" else {
      throw ObjectReferenceError(.protectFailed)
    }
    lock.withLock { calls += 1 }
    return "test:\(identity.id):\(identity.version)"
  }
  func restore(_ context: UserContext, reference: String, type: String) throws
    -> any ObjectReferenceIdentity
  {
    let parts = reference.split(separator: ":")
    guard context.actor == "actor", type == "order_item", parts.count == 3, parts[0] == "test",
      let id = Int64(parts[1]), let version = Int64(parts[2])
    else { throw ObjectReferenceError(.invalid) }
    lock.withLock { calls += 1 }
    return ObjectIdentity(id, version)
  }
}
final class ReferencesTests: XCTestCase {
  let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
  let vector = "tsr1.8PHy8_T19vf4-fr76QZDAHw60nTgCAhlcbWdSWjcDqGnUXUWqz3eO19VtUE"
  func ctx(_ runtime: TeaQLRuntime = .init()) -> UserContext {
    UserContext(
      runtime: runtime, actor: "actor", queryExecutor: Unused(), mutationExecutor: Unused(),
      requestPolicy: RequestPolicy { $0 })
  }

  func testVectorAndCanonicalFormat() throws {
    for bad in [
      nil, "", key + " ", String(key.dropLast()), key.replacingOccurrences(of: "8=", with: "9="),
    ] as [String?] {
      XCTAssertThrowsError(try EnvironmentAesGcmObjectReferenceCodec(encodedKey: bad))
    }
    let codec = try EnvironmentAesGcmObjectReferenceCodec(encodedKey: key)
    let context = ctx(try ObjectReferenceRuntimeBuilder().objectReferenceCodec(codec).build())
    let id = try context.restoreObjectReference(vector, expectedType: "order_item")
    XCTAssertEqual(id.id, Int64.min)
    XCTAssertEqual(id.version, Int64.max)
    let ciphertext = try context.protectObjectReference("order_item", identity: id)
    XCTAssertEqual(ciphertext.utf8.count, 64)
    XCTAssertNotEqual(ciphertext, try context.protectObjectReference("order_item", identity: id))
    XCTAssertEqual(
      try context.restoreObjectReference(ciphertext, expectedType: "order_item").id, Int64.min)
    XCTAssertThrowsError(try context.restoreObjectReference(ciphertext, expectedType: "OrderItem"))
    for bad in [
      vector + "=", String(vector.dropLast()) + "F",
      vector.replacingOccurrences(of: "tsr1.", with: "tqd1."), String(vector.dropLast(4)),
    ] {
      XCTAssertThrowsError(try context.restoreObjectReference(bad, expectedType: "order_item")) {
        XCTAssertEqual(($0 as? ObjectReferenceError)?.code, .invalid)
      }
    }
  }

  func testNestedLifecycleLoadAndReferenceOnly() throws {
    let codec = StubCodec()
    let host = try ObjectReferenceRuntimeBuilder().objectReferenceCodec(codec)
      .enableObjectReferences().build()
    let b = try ProtectedEntityJSON(ctx(host), mode: { _ in .createOrExisting }, warn: { _, _ in })
    var original = Source(12, -3)
    var partial = Source(4, 0)
    var fresh = Source(800, 0)
    fresh.teaqlEntityRoot.markAsNew(fresh.teaqlEntityKey)
    fresh.quantity = 5
    partial.hasVersion = false
    original.children = [partial, fresh, Source(16, 2)]
    let wire = try b.write(original)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
    XCTAssertNil(json["id"])
    XCTAssertEqual(json["_secureDocRef"] as? String, "test:12:-3")
    let children = try XCTUnwrap(json["children"] as? [[String: Any]])
    XCTAssertTrue(children[0].isEmpty)
    XCTAssertNil(children[1]["_secureDocRef"])
    XCTAssertEqual(children[1]["quantity"] as? Int, 5)
    XCTAssertEqual(children[2]["_secureDocRef"] as? String, "test:16:2")
    let back = try b.read(Source.self, from: wire)
    XCTAssertEqual(back.version, -3)
    XCTAssertEqual(back.children?[2].id, 16)
    var relation = Source(4, 1)
    relation.parent = 100
    let out = try XCTUnwrap(JSONSerialization.jsonObject(with: b.write(relation)) as? [String: Any])
    XCTAssertTrue((out["parent"] as? [String: Any])?.isEmpty == true)
    XCTAssertThrowsError(try ProtectedEntityJSON(ctx()))
  }

  func testTypedDTOMemberKeepsAbsolutePathAndDuplicates() throws {
    let codec = StubCodec()
    let binding = try ProtectedEntityJSON(
      ctx(ObjectReferenceRuntimeBuilder().objectReferenceCodec(codec).build()),
      mode: { $0.modelPath == "data" ? .createOnly : .existingOnly })
    let dto = Data(
      #"{"ordinary":{"id":0},"data":{"quantity":2},"rows":[{"_secureDocRef":"a","_secureDocRef":"b"}]}"#
        .utf8)
    XCTAssertEqual(
      try binding.readMember(Source.self, from: dto, at: .property("data")).quantity, 2)
    XCTAssertThrowsError(try binding.readMember([Source].self, from: dto, at: .property("rows"))) {
      XCTAssertEqual(($0 as? ObjectReferenceError)?.location.instancePath, "/rows/0")
      XCTAssertEqual(($0 as? ObjectReferenceError)?.code, .duplicate)
    }
  }

  func testIdentityValidationPrecedesBindingAndChecksNestedPositions() throws {
    let codec = StubCodec()
    let binding = try ProtectedEntityJSON(
      ctx(ObjectReferenceRuntimeBuilder().objectReferenceCodec(codec).build()))
    let cases: [(String, ObjectReferenceCode)] = [
      (#"{"id":null}"#, .rawIdentity), (#"{"version":0,"_secureDocRef":"test:1:1"}"#, .rawIdentity),
      ("{}", .required),
      (#"{"_secureDocRef":null}"#, .invalid), (#"{"_secureDocRef":17}"#, .invalid),
      (#"{"_secureDocRef":"test:1:1","_secureDocRef":"test:1:1"}"#, .duplicate),
      (#"{"id":0,"\u0069d":1}"#, .duplicate),
    ]
    for (input, code) in cases {
      XCTAssertThrowsError(try binding.read(Source.self, from: Data(input.utf8))) {
        XCTAssertEqual(($0 as? ObjectReferenceError)?.code, code)
      }
    }
    XCTAssertEqual(codec.calls, 0)
    let wire = Data(#"[{"_secureDocRef":"test:1:1","children":[{"id":12}]}]"#.utf8)
    XCTAssertThrowsError(try binding.read([Source].self, from: wire)) {
      XCTAssertEqual(($0 as? ObjectReferenceError)?.location.instancePath, "/0/children/0")
    }
  }
}
