import Foundation

public enum SQLParameterLogPolicy: String, Sendable, Equatable, Codable {
  case unknown, plain, masked, credential

  public static func field(_ name: String, in entity: EntityDescriptor) -> Self {
    if let property = entity.property(named: name) {
      if LogPrivacy.credential(property.name) || LogPrivacy.credential(property.modelName ?? property.name)
        || LogPrivacy.credential(property.column) { return .credential }
      if let maskFields = entity.auditMaskFields {
        return maskFields.contains(property.modelName ?? property.name) ? .masked : .plain
      }
      return .unknown
    }
    return .unknown
  }
}
