import Foundation

/// The keyed Foundation decoder coalesces duplicate members. Keep incoming members
/// ordered until identity validation, and leave ordinary scalar decoding to Foundation.
enum OrderedJSON: Sendable {
  case object([(String, OrderedJSON)])
  case array([OrderedJSON])
  case scalar(Data)
  var isNull: Bool {
    if case .scalar(let data) = self { return data == Data("null".utf8) }
    return false
  }
  func data() throws -> Data {
    switch self {
    case .scalar(let data): return data
    case .array(let nodes):
      var bytes = Data([91])
      for (i, child) in nodes.enumerated() {
        if i > 0 { bytes.append(44) }
        bytes.append(try child.data())
      }
      bytes.append(93)
      return bytes
    case .object(let fields):
      var bytes = Data([123])
      for (i, field) in fields.enumerated() {
        if i > 0 { bytes.append(44) }
        bytes.append(try JSONEncoder().encode(field.0))
        bytes.append(58)
        bytes.append(try field.1.data())
      }
      bytes.append(125)
      return bytes
    }
  }

  struct Parser {
    let bytes: [UInt8]
    var offset = 0
    init(_ data: Data) { bytes = Array(data) }
    private var invalid: DecodingError {
      .dataCorrupted(.init(codingPath: [], debugDescription: "Invalid entity JSON"))
    }
    mutating func document() throws -> OrderedJSON {
      if !(bytes.count <= 1_048_576) { throw invalid }
      let root = try value(0)
      space()
      if offset != bytes.count { throw invalid }
      return root
    }
    mutating func space() {
      while offset < bytes.count && [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 }
    }
    mutating func take(_ b: UInt8) -> Bool {
      space()
      if !(offset < bytes.count) || !(bytes[offset] == b) { return false }
      offset += 1
      return true
    }
    mutating func string() throws -> (String, Data) {
      space()
      let start = offset
      if !(take(34)) { throw invalid }
      var escaped = false
      while offset < bytes.count {
        let c = bytes[offset]
        offset += 1
        if !escaped && c == 34 {
          let data = Data(bytes[start..<offset])
          return (try JSONDecoder().decode(String.self, from: data), data)
        }
        escaped = !escaped && c == 92
      }
      throw invalid
    }
    mutating func value(_ depth: Int) throws -> OrderedJSON {
      space()
      if !(depth <= 64) || !(offset < bytes.count) { throw invalid }
      if take(123) {
        var fields: [(String, OrderedJSON)] = []
        if take(125) { return .object(fields) }
        while true {
          let (key, _) = try string()
          if !(take(58)) { throw invalid }
          fields.append((key, try value(depth + 1)))
          if take(125) { return .object(fields) }
          if !(take(44)) { throw invalid }
        }
      }
      if take(91) {
        var items: [OrderedJSON] = []
        if take(93) { return .array(items) }
        while true {
          items.append(try value(depth + 1))
          if take(93) { return .array(items) }
          if !(take(44)) { throw invalid }
        }
      }
      if bytes[offset] == 34 { return .scalar(try string().1) }
      let start = offset
      while offset < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) {
        offset += 1
      }
      if !(offset > start) { throw invalid }
      let data = Data(bytes[start..<offset])
      _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
      return .scalar(data)
    }
  }
}
