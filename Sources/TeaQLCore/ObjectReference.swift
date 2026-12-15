import Foundation

public protocol ObjectReferenceIdentity: Sendable {
  var id: Int64 { get }
  var version: Int64 { get }
}
public protocol ObjectReferenceCodec: Sendable {
  func protect(_ context: UserContext, type: String, identity: any ObjectReferenceIdentity) throws
    -> String
  func restore(_ context: UserContext, reference: String, type: String) throws
    -> any ObjectReferenceIdentity
}

public enum ObjectReferenceCode: String, Sendable {
  case configuration = "REFERENCE_CONFIGURATION"
  case unavailable = "REFERENCE_UNAVAILABLE"
  case protectFailed = "REFERENCE_PROTECT_FAILED"
  case invalid = "REFERENCE_INVALID"
  case restoreFailed = "REFERENCE_RESTORE_FAILED"
  case required = "REFERENCE_REQUIRED"
  case rawIdentity = "REFERENCE_RAW_IDENTITY"
  case duplicate = "REFERENCE_DUPLICATE_MEMBER"
  case collision = "REFERENCE_FIELD_COLLISION"
  case inputMode = "REFERENCE_INPUT_MODE"
}
public struct ObjectReferenceError: Error, Sendable {
  public let code: ObjectReferenceCode
  public let location: ObjectLocation
  public init(_ code: ObjectReferenceCode, _ location: ObjectLocation = .init()) {
    self.code = code
    self.location = location
  }
}

extension UserContext {
  public func protectObjectReference(_ type: String, identity: any ObjectReferenceIdentity) throws
    -> String
  {
    if let codec = runtime.objectReferenceCodec {
      do {
        let ref = try codec.protect(self, type: type, identity: identity)
        if ref.isEmpty { throw ObjectReferenceError(.protectFailed) }
        return ref
      } catch let failure as ObjectReferenceError { throw failure } catch {
        throw ObjectReferenceError(.protectFailed)
      }
    }
    throw ObjectReferenceError(.unavailable)
  }
  public func restoreObjectReference(_ reference: String, expectedType: String) throws
    -> any ObjectReferenceIdentity
  {
    if let codec = runtime.objectReferenceCodec {
      do { return try codec.restore(self, reference: reference, type: expectedType) } catch let
        failure as ObjectReferenceError
      { throw failure } catch { throw ObjectReferenceError(.restoreFailed) }
    }
    throw ObjectReferenceError(.unavailable)
  }
}
