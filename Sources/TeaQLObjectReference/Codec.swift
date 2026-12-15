import Crypto
import Foundation
import TeaQLCore

public struct ObjectIdentity: ObjectReferenceIdentity {
  public let id: Int64
  public let version: Int64
  public init(_ id: Int64, _ version: Int64) {
    self.id = id
    self.version = version
  }
}

public struct EnvironmentAesGcmObjectReferenceCodec: ObjectReferenceCodec {
  private let key: SymmetricKey
  public init() throws {
    try self.init(encodedKey: ProcessInfo.processInfo.environment["TEAQL_SECURE_DOC_REF_KEY"])
  }
  init(encodedKey: String?) throws {
    if let text = encodedKey,
      text.utf8.count == 44,
      let data = Data(base64Encoded: text),
      data.count == 32,
      data.base64EncodedString() == text {
      self.key = SymmetricKey(data: data)
      return
    }
    throw ObjectReferenceError(.configuration)
  }
  private func aad(_ type: String) -> Data {
    Data("teaql.secure-doc-ref.tsr1\0".utf8) + Data(type.utf8)
  }
  private func format(_ data: Data) -> String {
    "tsr1."
      + data.base64EncodedString().replacingOccurrences(of: "=", with: "")
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
  }
  public func protect(_ context: UserContext, type: String, identity: any ObjectReferenceIdentity)
    throws -> String
  {
    if type.isEmpty { throw ObjectReferenceError(.protectFailed) }
    var data = withUnsafeBytes(of: identity.id.bigEndian) { Data($0) }
    withUnsafeBytes(of: identity.version.bigEndian) { data.append(contentsOf: $0) }
    do {
      let box = try AES.GCM.seal(data, using: key, authenticating: aad(type))
      if let combined = box.combined {
        return format(combined)
      }
      throw ObjectReferenceError(.protectFailed)
    } catch { throw ObjectReferenceError(.protectFailed) }
  }

  public func restore(_ context: UserContext, reference: String, type: String) throws
    -> any ObjectReferenceIdentity
  {
    if type.isEmpty || reference.utf8.count != 64 || !(reference.hasPrefix("tsr1.")) {
      throw ObjectReferenceError(.invalid)
    }
    let encoded = reference.dropFirst(5).replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    if let data = Data(base64Encoded: encoded + "="), data.count == 44, format(data) == reference {
      do {
        let clear = try AES.GCM.open(
          AES.GCM.SealedBox(combined: data), using: key, authenticating: aad(type))
        return clear.withUnsafeBytes { bytes in
          ObjectIdentity(
            Int64(bigEndian: bytes.loadUnaligned(as: Int64.self)),
            Int64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: Int64.self)))
        }
      } catch { throw ObjectReferenceError(.invalid) }
    }
    throw ObjectReferenceError(.invalid)
  }
}

public struct ObjectReferenceRuntimeBuilder: Sendable {
  private var enabled = false
  private var custom: (any ObjectReferenceCodec)?
  public init() {}
  public func enableObjectReferences() -> Self {
    var b = self
    b.enabled = true
    return b
  }
  public func objectReferenceCodec(_ codec: any ObjectReferenceCodec) -> Self {
    var b = self
    b.custom = codec
    return b
  }
  public func build(_ runtime: TeaQLRuntime = .init()) throws -> TeaQLRuntime {
    var host = runtime
    switch custom {
    case let custom?:
      host.installObjectReferenceCodec(custom)
    default:
      if enabled {
        host.installObjectReferenceCodec(try EnvironmentAesGcmObjectReferenceCodec())
      }
    }
    return host
  }
}
