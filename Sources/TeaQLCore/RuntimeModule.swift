import Foundation

/// A generated, passive inventory of TeaQL runtime metadata.
public struct RuntimeModule: Sendable {
  public let name: String
  public let entities: [EntityDescriptor]
  public let checkers: [String: any EntityChecker]
  /// Generated application-layer bootstrap. It runs after physical schema
  /// creation and uses the ordinary typed Mutation lifecycle.
  package let generatedBootstrap: (@Sendable (UserContext) async throws -> Void)?
  public let wireMetadata: [String: WireEntityMetadata]
  /// Canonical model reference -> required active-root type. No application
  /// tenant/permission interpretation or mutable execution state lives here.
  public let contextRootFields: [String: [String: String]]
  public let contextFixFields: [String: [String: ContextFieldFunctions]]
  public let checkerPresentation: CheckerPresentationModel

  public init(
    name: String, entities: [EntityDescriptor],
    checkers: [String: any EntityChecker] = [:],
    generatedBootstrap: (@Sendable (UserContext) async throws -> Void)? = nil,
    wireMetadata: [String: WireEntityMetadata] = [:],
    contextRootFields: [String: [String: String]] = [:],
    contextFixFields: [String: [String: ContextFieldFunctions]] = [:],
    checkerPresentation: CheckerPresentationModel = .empty
  ) {
    precondition(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    self.name = name
    self.entities = entities
    self.checkers = checkers
    self.generatedBootstrap = generatedBootstrap
    self.wireMetadata = wireMetadata
    self.contextRootFields = contextRootFields
    self.contextFixFields = contextFixFields
    self.checkerPresentation = checkerPresentation
  }
}

/// Application-owned runtime assembly. Installing metadata never changes a database schema.
public struct TeaQLRuntime: Sendable {
  public private(set) var objectReferenceCodec: (any ObjectReferenceCodec)?
  public mutating func installObjectReferenceCodec(_ codec: any ObjectReferenceCodec) {
    objectReferenceCodec = codec
  }
  public let runtimeLogger: RuntimeLogger
  private var descriptorsByName: [String: EntityDescriptor] = [:]
  private var checkersByName: [String: any EntityChecker] = [:]
  private var wireMetadataByName: [String: WireEntityMetadata] = [:]
  private var managedRootsByName: [String: [String: String]] = [:]
  private var contextFixByName: [String: [String: ContextFieldFunctions]] = [:]
  package private(set) var checkerPresentation: CheckerPresentationModel = .empty

  public init(runtimeLogger: RuntimeLogger = RuntimeLogger.defaultLogger()) { self.runtimeLogger = runtimeLogger }

  /// Compose modules and resolve their known model names before startup.
  public init(modules: [RuntimeModule], loggingOptions: RuntimeLoggingOptions = RuntimeLoggingOptions()) throws {
    var options = loggingOptions
    if options.modelNames.isEmpty { options.modelNames = Array(Set(modules.map(\.name))).sorted() }
    self.runtimeLogger = try RuntimeLogger(options)
    for module in modules { try install(module) }
  }

  public mutating func install(_ module: RuntimeModule) throws {
    let mergedPresentation = try checkerPresentation.merging(module.checkerPresentation)
    for descriptor in module.entities { try ModeledInteger32.validateMetadata(descriptor) }
    let available = Dictionary(module.entities.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    for (entity, fields) in module.contextFixFields {
      if let descriptor = available[entity] ?? descriptorsByName[entity] {
        for (field, declaration) in fields {
          if let property = descriptor.property(named: field),
            field == (property.modelName ?? property.name),
            !property.isID,
            !property.isVersion,
            declaration.create != nil || declaration.update != nil,
            declaration.create.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            declaration.update.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
            property.createFunction == nil || property.createFunction == declaration.create,
            property.updateFunction == nil || property.updateFunction == declaration.update {
            continue
          }
          throw TeaQLError.execution("Context Fix requires canonical non-identity fields and consistent functions")
        }
        continue
      }
      throw TeaQLError.execution("Context Fix requires a modeled entity")
    }
    for (name, fields) in module.contextRootFields {
      if let entity = available[name] ?? descriptorsByName[name], !fields.isEmpty {
        for (field, target) in fields {
          if let property = entity.property(named: field),
            field == (property.modelName ?? property.name),
            property.isRelation,
            !property.isID,
            !property.isVersion,
            property.type == .int || property.type == .uint,
            property.referencedEntity == target,
            available[target] != nil || descriptorsByName[target] != nil {
            continue
          }
          throw TeaQLError.execution("Invalid context-root metadata for \(name).\(field)")
        }
        if let existing = managedRootsByName[name], existing != fields {
          throw TeaQLError.execution("Conflicting context-root metadata for \(name)")
        }
        continue
      }
      throw TeaQLError.execution("Invalid context-root metadata for \(name)")
    }
    for descriptor in module.entities {
      if let existing = descriptorsByName[descriptor.name], existing != descriptor {
        throw TeaQLError.execution(
          "Conflicting entity descriptor \(descriptor.name) while installing module \(module.name)")
      }
      descriptorsByName[descriptor.name] = descriptor
    }
    for (name, checker) in module.checkers { checkersByName[name] = checker }
    for (name, metadata) in module.wireMetadata { wireMetadataByName[name] = metadata }
    for (name, fields) in module.contextRootFields { managedRootsByName[name] = fields }
    for (name, fields) in module.contextFixFields { contextFixByName[name, default: [:]].merge(fields) { _, new in new } }
    checkerPresentation = mergedPresentation
  }

  public var entities: [EntityDescriptor] {
    descriptorsByName.values.sorted { $0.name < $1.name }
  }

  public func entity(named name: String) -> EntityDescriptor? {
    descriptorsByName[name]
  }

  public func checker(named name: String) -> (any EntityChecker)? { checkersByName[name] }
  public func wireMetadata(named name: String) -> WireEntityMetadata? { wireMetadataByName[name] }
  package func contextRootFields(named name: String) -> [String: String] { managedRootsByName[name] ?? [:] }
  package func contextFixFields(named name: String) -> [String: ContextFieldFunctions] { contextFixByName[name] ?? [:] }
}
