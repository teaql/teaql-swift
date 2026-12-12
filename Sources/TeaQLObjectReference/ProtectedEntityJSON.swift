import Foundation
import TeaQLCore

public enum ReferenceInputMode: Sendable { case existingOnly, createOnly, createOrExisting }

/// Trusted model name and lifecycle overrides support older generated naming profiles.
public struct ProtectedEntityJSON: Sendable {
  public let context: UserContext
  let mode: @Sendable (ObjectLocation) -> ReferenceInputMode
  let typeName: @Sendable (EntityDescriptor) -> String
  let warn: @Sendable (String, ObjectLocation) -> Void
  public init(
    _ context: UserContext,
    mode: @escaping @Sendable (ObjectLocation) -> ReferenceInputMode = { _ in .existingOnly },
    typeName: @escaping @Sendable (EntityDescriptor) -> String = {
      ProtectedEntityJSON.canonicalObjectType($0.name)
    },
    warn: (@Sendable (String, ObjectLocation) -> Void)? = nil
  ) throws {
    guard context.runtime.objectReferenceCodec != nil else {
      throw ObjectReferenceError(.unavailable)
    }
    self.context = context
    self.mode = mode
    self.typeName = typeName
    self.warn =
      warn ?? { type, path in
        context.runtimeLogger.write(
          .warn, event: "object_reference.incomplete",
          message: "Object identity is incomplete",
          safeFields: ["type": type, "path": path.modelPath])
      }
  }

  public func write<T: TeaQLEntity>(_ entity: T, at path: ObjectLocation = .init()) throws -> Data {
    try JSONEncoder().encode(Outbound(self, entity, path))
  }
  public func write<T: TeaQLEntity>(_ entities: [T], at path: ObjectLocation = .init()) throws
    -> Data
  {
    try JSONEncoder().encode(
      entities.enumerated().map { Outbound(self, $0.element, path.index($0.offset)) })
  }
  public static func canonicalObjectType(_ name: String) -> String {
    let words = name.replacingOccurrences(
      of: "([A-Z]+)([A-Z][a-z])", with: "$1_$2", options: .regularExpression
    )
    .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1_$2", options: .regularExpression)
    return words.lowercased()
  }
  func aliases(_ prop: PropertyDescriptor, in descriptor: EntityDescriptor) -> Set<String> {
    let canonical = prop.modelName ?? prop.name
    var result: Set<String> = [prop.name, canonical]
    if let field = context.runtime.wireMetadata(named: descriptor.name)?.fields[canonical] {
      result.insert(field.wireName)
      result.formUnion(field.aliases)
    }
    return result
  }
  func validate(_ descriptor: EntityDescriptor, _ path: ObjectLocation) throws {
    guard
      !descriptor.properties.contains(where: {
        aliases($0, in: descriptor).contains("_secureDocRef")
      })
    else {
      throw ObjectReferenceError(.collision, path)
    }
  }
}

struct Key: CodingKey {
  let stringValue: String
  var intValue: Int? { nil }
  init(_ name: String) { stringValue = name }
  init?(stringValue: String) { self.init(stringValue) }
  init?(intValue: Int) { return nil }
}
private protocol ArrayValues { var objects: [any Encodable] { get } }
extension Array: ArrayValues where Element: Encodable {
  fileprivate var objects: [any Encodable] { map { $0 as any Encodable } }
}
private protocol Unwrapped { var wrapped: (any Encodable)? { get } }
extension Optional: Unwrapped where Wrapped: Encodable {
  fileprivate var wrapped: (any Encodable)? { self.map { $0 as any Encodable } }
}

private func unwrap(_ value: any Encodable) -> (any Encodable)? {
  if let optional = value as? any Unwrapped { return optional.wrapped }
  return value
}

private final class OutputIdentity {
  var id: Int64?
  var version: Int64?
  var encountered: Set<String> = []
  func take(_ value: (any Encodable)?, property: PropertyDescriptor, path: ObjectLocation) throws {
    guard encountered.insert(property.name).inserted else {
      throw ObjectReferenceError(.duplicate, path)
    }
    guard let value else { return }
    let n: Int64?
    switch value {
    case let x as Int64: n = x
    case let x as Int: n = Int64(exactly: x)
    case let x as UInt64: n = Int64(exactly: x)
    case let x as String: n = Int64(x)
    default: n = nil
    }
    guard let n else { throw ObjectReferenceError(.protectFailed, path) }
    if property.isID { id = n } else { version = n }
  }
}

private struct Outbound: Encodable {
  let binding: ProtectedEntityJSON
  let entity: any TeaQLEntity
  let path: ObjectLocation
  init(_ binding: ProtectedEntityJSON, _ entity: any TeaQLEntity, _ path: ObjectLocation) {
    self.binding = binding
    self.entity = entity
    self.path = path
  }
  func encode(to encoder: Encoder) throws {
    let descriptor = type(of: entity).descriptor
    try binding.validate(descriptor, path)
    let identity = OutputIdentity()
    try entity.encode(
      to: OutputEncoder(
        base: encoder, binding: binding, descriptor: descriptor, path: path, identity: identity))
    if let rooted = entity as? any TeaQLMutationRootedEntity,
      rooted.teaqlEntityRoot.isNew(rooted.teaqlEntityKey)
    {
      return
    }
    let modelType = binding.typeName(descriptor)
    guard let id = identity.id, let version = identity.version else {
      binding.warn(modelType, path)
      return
    }
    do {
      let identity = entity as? any ObjectReferenceIdentity ?? ObjectIdentity(id, version)
      let token = try binding.context.protectObjectReference(modelType, identity: identity)
      var keyed = encoder.container(keyedBy: Key.self)
      try keyed.encode(token, forKey: Key("_secureDocRef"))
    } catch let failure as ObjectReferenceError { throw ObjectReferenceError(failure.code, path) }
  }
}

private struct OutputEncoder: Encoder {
  var codingPath: [CodingKey] { base.codingPath }
  var userInfo: [CodingUserInfoKey: Any] { base.userInfo }
  let base: Encoder, binding: ProtectedEntityJSON, descriptor: EntityDescriptor,
    path: ObjectLocation, identity: OutputIdentity
  func container<K: CodingKey>(keyedBy type: K.Type) -> KeyedEncodingContainer<K> {
    .init(OutputFields<K>(base: base.container(keyedBy: type), host: self))
  }
  func unkeyedContainer() -> UnkeyedEncodingContainer { base.unkeyedContainer() }
  func singleValueContainer() -> SingleValueEncodingContainer { base.singleValueContainer() }
}

private struct OutputFields<K: CodingKey>: KeyedEncodingContainerProtocol {
  typealias Key = K
  var base: KeyedEncodingContainer<K>
  let host: OutputEncoder
  var codingPath: [CodingKey] { base.codingPath }
  mutating func encodeNil(forKey key: K) throws {
    if try capture(nil, key) { return }
    try base.encodeNil(forKey: key)
  }
  private func capture(_ value: (any Encodable)?, _ key: K) throws -> Bool {
    let name = key.stringValue
    guard name != "_secureDocRef" else { throw ObjectReferenceError(.collision, host.path) }
    if let property = host.descriptor.properties.first(where: {
      host.binding.aliases($0, in: host.descriptor).contains(name)
    }),
      property.isID || property.isVersion
    {
      try host.identity.take(value, property: property, path: host.path)
      return true
    }
    return false
  }
  mutating func encode<T: Encodable>(_ value: T, forKey key: K) throws {
    let object = unwrap(value)
    if try capture(object, key) { return }
    let field = host.descriptor.property(named: key.stringValue)
    let path = host.path.property(field?.modelName ?? key.stringValue)
    guard let object else {
      try base.encodeNil(forKey: key)
      return
    }
    if let entity = object as? any TeaQLEntity {
      try base.encode(Outbound(host.binding, entity, path), forKey: key)
    } else if let values = object as? any ArrayValues,
      let entities = values.objects as? [any TeaQLEntity]
    {
      try base.encode(
        entities.enumerated().map { Outbound(host.binding, $0.element, path.index($0.offset)) },
        forKey: key)
    } else if let field, field.isRelation {
      host.binding.warn(field.referencedEntity ?? field.name, path)
      try base.encode([String: String](), forKey: key)
    } else {
      try base.encode(value, forKey: key)
    }
  }
  mutating func nestedContainer<N: CodingKey>(keyedBy type: N.Type, forKey key: K)
    -> KeyedEncodingContainer<N>
  {
    base.nestedContainer(keyedBy: type, forKey: key)
  }
  mutating func nestedUnkeyedContainer(forKey key: K) -> UnkeyedEncodingContainer {
    base.nestedUnkeyedContainer(forKey: key)
  }
  mutating func superEncoder() -> Encoder { base.superEncoder() }
  mutating func superEncoder(forKey key: K) -> Encoder { base.superEncoder(forKey: key) }
}
