import Foundation
import TeaQLCore

struct Input: Decoder {
  let binding: ProtectedEntityJSON, node: OrderedJSON, path: ObjectLocation
  var descriptor: EntityDescriptor? = nil
  var codingPath: [CodingKey] { [] }
  var userInfo: [CodingUserInfoKey: Any] { [:] }
  var wrongType: DecodingError {
    .dataCorrupted(
      .init(codingPath: codingPath, debugDescription: "Unexpected JSON type at " + path.modelPath))
  }

  func read<T: Decodable>(_ type: T.Type) throws -> T {
    if let entity = type as? any TeaQLEntity.Type {
      return try T(from: prepare(entity.descriptor))
    }
    switch node {
    case .scalar: return try JSONDecoder().decode(T.self, from: node.data())
    default: return try T(from: self)
    }
  }
  func prepare(_ schema: EntityDescriptor) throws -> Input {
    try binding.validate(schema, path)
    guard case .object(let incoming) = node else { throw ObjectReferenceError(.rawIdentity, path) }
    guard let id = schema.idProperty, let version = schema.versionProperty else {
      throw ObjectReferenceError(.unavailable, path)
    }
    let idNames = binding.aliases(id, in: schema)
    let versionNames = binding.aliases(version, in: schema)
    var seenId = false
    var seenVersion = false
    var token: OrderedJSON?
    var plain: [(String, OrderedJSON)] = []
    for (key, value) in incoming {
      if key == "_secureDocRef" {
        guard token == nil else { throw ObjectReferenceError(.duplicate, path) }
        token = value
      } else if idNames.contains(key) {
        guard !seenId else { throw ObjectReferenceError(.duplicate, path) }
        seenId = true
      } else if versionNames.contains(key) {
        guard !seenVersion else { throw ObjectReferenceError(.duplicate, path) }
        seenVersion = true
      } else {
        plain.append((key, value))
      }
    }
    guard !seenId && !seenVersion else { throw ObjectReferenceError(.rawIdentity, path) }
    let mode = binding.mode(path)
    if let token {
      guard case .scalar(let bytes) = token,
        let ref = try? JSONDecoder().decode(String.self, from: bytes), !ref.isEmpty
      else {
        throw ObjectReferenceError(.invalid, path)
      }
      guard mode != .createOnly else { throw ObjectReferenceError(.inputMode, path) }
      do {
        let identity = try binding.context.restoreObjectReference(
          ref, expectedType: binding.typeName(schema))
        plain.append((id.name, .scalar(Data(String(identity.id).utf8))))
        plain.append((version.name, .scalar(Data(String(identity.version).utf8))))
      } catch let failure as ObjectReferenceError { throw ObjectReferenceError(failure.code, path) }
    } else if mode == .existingOnly {
      throw ObjectReferenceError(.required, path)
    }
    return Input(binding: binding, node: .object(plain), path: path, descriptor: schema)
  }

  func child(_ key: String, _ value: OrderedJSON) throws -> Input {
    let property = descriptor?.property(named: key)
    let at = path.property(property?.modelName ?? key)
    if property?.isRelation == true {
      switch value {
      case .object: break
      case .array(let items):
        for (index, item) in items.enumerated() {
          guard case .object = item else {
            throw ObjectReferenceError(.rawIdentity, at.index(index))
          }
        }
      case .scalar where !value.isNull: throw ObjectReferenceError(.rawIdentity, at)
      case .scalar: break
      }
    }
    return Input(binding: binding, node: value, path: at)
  }
  func container<K: CodingKey>(keyedBy type: K.Type) throws -> KeyedDecodingContainer<K> {
    guard case .object(let pairs) = node else { throw wrongType }
    return .init(
      Fields<K>(input: self, values: Dictionary(pairs, uniquingKeysWith: { _, latest in latest })))
  }
  func unkeyedContainer() throws -> UnkeyedDecodingContainer {
    guard case .array(let values) = node else { throw wrongType }
    return Items(input: self, values: values)
  }
  func singleValueContainer() throws -> SingleValueDecodingContainer { Single(input: self) }
}

private struct Fields<K: CodingKey>: KeyedDecodingContainerProtocol {
  typealias Key = K
  let input: Input, values: [String: OrderedJSON]
  var codingPath: [CodingKey] { input.codingPath }
  var allKeys: [K] { values.keys.compactMap { K(stringValue: $0) } }
  func contains(_ key: K) -> Bool { values[key.stringValue] != nil }
  private func at(_ key: K) throws -> Input {
    guard let value = values[key.stringValue] else {
      throw DecodingError.keyNotFound(
        key, .init(codingPath: codingPath, debugDescription: "Required JSON member missing"))
    }
    return try input.child(key.stringValue, value)
  }
  func decodeNil(forKey key: K) throws -> Bool { try at(key).node.isNull }
  func decode<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T { try at(key).read(type) }
  func nestedContainer<N: CodingKey>(keyedBy type: N.Type, forKey key: K) throws
    -> KeyedDecodingContainer<N>
  { try at(key).container(keyedBy: type) }
  func nestedUnkeyedContainer(forKey key: K) throws -> UnkeyedDecodingContainer {
    try at(key).unkeyedContainer()
  }
  func superDecoder() throws -> Decoder { input }
  func superDecoder(forKey key: K) throws -> Decoder { try at(key) }
}

private struct Items: UnkeyedDecodingContainer {
  let input: Input, values: [OrderedJSON]
  var currentIndex = 0
  var count: Int? { values.count }
  var isAtEnd: Bool { currentIndex >= values.count }
  var codingPath: [CodingKey] { input.codingPath }
  private mutating func next() throws -> Input {
    guard !isAtEnd else { throw input.wrongType }
    defer { currentIndex += 1 }
    return Input(
      binding: input.binding, node: values[currentIndex], path: input.path.index(currentIndex))
  }
  mutating func decodeNil() throws -> Bool {
    if !isAtEnd && values[currentIndex].isNull {
      currentIndex += 1
      return true
    }
    return false
  }
  mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try next().read(type) }
  mutating func nestedContainer<K: CodingKey>(keyedBy type: K.Type) throws
    -> KeyedDecodingContainer<K>
  { try next().container(keyedBy: type) }
  mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
    try next().unkeyedContainer()
  }
  mutating func superDecoder() throws -> Decoder { try next() }
}
private protocol ArrayType {}
extension Array: ArrayType {}

private struct Single: SingleValueDecodingContainer {
  let input: Input
  var codingPath: [CodingKey] { input.codingPath }
  func decodeNil() -> Bool { input.node.isNull }
  func decode<T: Decodable>(_ type: T.Type) throws -> T {
    if type is any TeaQLEntity.Type || type is any ArrayType.Type { return try input.read(type) }
    return try JSONDecoder().decode(type, from: input.node.data())
  }
}

extension ProtectedEntityJSON {
  public func read<T: TeaQLEntity>(
    _ type: T.Type, from data: Data, at path: ObjectLocation = .init()
  ) throws -> T {
    var parser = OrderedJSON.Parser(data)
    let node = try parser.document()
    return try Input(binding: self, node: node, path: path).read(T.self)
  }
  public func read<T: TeaQLEntity>(
    _ type: [T].Type, from data: Data, at path: ObjectLocation = .init()
  ) throws -> [T] {
    var parser = OrderedJSON.Parser(data)
    let node = try parser.document()
    return try Input(binding: self, node: node, path: path).read([T].self)
  }

  /// Select a declared member in raw DTO JSON before Foundation can coalesce duplicate keys.
  public func readMember<T: TeaQLEntity>(_ type: T.Type, from dto: Data, at path: ObjectLocation)
    throws -> T
  {
    try selectedInput(dto, path).read(type)
  }
  public func readMember<T: TeaQLEntity>(_ type: [T].Type, from dto: Data, at path: ObjectLocation)
    throws -> [T]
  {
    try selectedInput(dto, path).read(type)
  }
  private func selectedInput(_ data: Data, _ path: ObjectLocation) throws -> Input {
    var parser = OrderedJSON.Parser(data)
    var node = try parser.document()
    var position = ObjectLocation()
    for part in path.segments {
      switch (part, node) {
      case (.property(let key), .object(let members)):
        position = position.property(key)
        let values = members.filter { $0.0 == key }
        guard values.count <= 1 else { throw ObjectReferenceError(.duplicate, position) }
        guard let first = values.first else { throw ObjectReferenceError(.required, position) }
        node = first.1
      case (.index(let index), .array(let items)):
        position = position.index(index)
        guard items.indices.contains(index) else { throw ObjectReferenceError(.required, position) }
        node = items[index]
      default: throw ObjectReferenceError(.inputMode, position)
      }
    }
    return Input(binding: self, node: node, path: path)
  }
}
