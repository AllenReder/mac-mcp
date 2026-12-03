import CoreFoundation
import Foundation

/// Minimal MIME parser that extracts text/plain and text/html bodies from raw messages. Used only for mail_read get with format=html.
enum MIME {
  struct Part {
    var headers: [(name: String, value: String)]
    var body: [UInt8]
    var children: [Part] = []

    func header(_ name: String) -> String? {
      headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var contentType: (type: String, params: [String: String]) {
      MIME.parseParams(header("Content-Type") ?? "text/plain")
    }

    var isAttachment: Bool {
      guard let d = header("Content-Disposition") else { return false }
      return MIME.parseParams(d).type == "attachment"
    }
  }

  /// Parses header parameters, e.g. "text/html; charset=\"utf-8\"" -> ("text/html", ["charset": "utf-8"]). Lowercases the type and parameter names.
  static func parseParams(_ value: String) -> (type: String, params: [String: String]) {
    var parts: [String] = []
    var cur = ""
    var quoted = false
    for ch in value {
      if ch == "\"" { quoted.toggle() }
      if ch == ";" && !quoted {
        parts.append(cur)
        cur = ""
      } else {
        cur.append(ch)
      }
    }
    parts.append(cur)
    let type = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    var params: [String: String] = [:]
    for p in parts.dropFirst() {
      guard let eq = p.firstIndex(of: "=") else { continue }
      let k = p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
      var v = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
      if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
      params[k] = v
    }
    return (type, params)
  }

  /// Parses a MIME entity (headers + body), recursing into multipart bodies.
  static func parse(_ bytes: [UInt8], depth: Int = 0) -> Part {
    let (headerBytes, body) = splitHeader(bytes)
    var part = Part(headers: parseHeaders(headerBytes), body: body)
    let ct = part.contentType
    if ct.type.hasPrefix("multipart/"), let boundary = ct.params["boundary"], !boundary.isEmpty, depth < 20 {
      part.children = splitMultipart(body, boundary: boundary).map { parse($0, depth: depth + 1) }
    }
    return part
  }

  static func splitHeader(_ b: [UInt8]) -> (header: [UInt8], body: [UInt8]) {
    var i = 0
    // Blank line separating headers from body: \r\n\r\n or \n\n
    while i < b.count {
      if b[i] == 10 {
        if i + 1 < b.count && b[i + 1] == 10 { return (Array(b[..<i]), Array(b[(i + 2)...])) }
        if i + 2 < b.count && b[i + 1] == 13 && b[i + 2] == 10 { return (Array(b[..<i]), Array(b[(i + 3)...])) }
      }
      i += 1
    }
    return (b, [])
  }

  static func parseHeaders(_ b: [UInt8]) -> [(name: String, value: String)] {
    let text = String(decoding: b.filter { $0 != 13 }, as: UTF8.self)
    var out: [(String, String)] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      if let f = line.first, f == " " || f == "\t", !out.isEmpty {
        out[out.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces)
      } else if let colon = line.firstIndex(of: ":") {
        out.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
      }
    }
    return out
  }

  /// Splits a multipart body on "--boundary" lines, discarding preamble and epilogue.
  static func splitMultipart(_ body: [UInt8], boundary: String) -> [[UInt8]] {
    let delim = Array(("--" + boundary).utf8)
    var parts: [[UInt8]] = []
    var lines: [[UInt8]] = []
    var start = 0
    for i in 0...body.count where i == body.count || body[i] == 10 {
      lines.append(Array(body[start..<i]))
      start = i + 1
    }
    var current: [[UInt8]]?
    for var line in lines {
      if line.last == 13 { line.removeLast() }
      if line.starts(with: delim) {
        let rest = line.dropFirst(delim.count)
        if let c = current { parts.append(Array(c.joined(separator: [13, 10]))) }
        if rest.starts(with: [45, 45]) { return parts }  // closing "--"
        current = []
        continue
      }
      current?.append(line)
    }
    if let c = current { parts.append(Array(c.joined(separator: [13, 10]))) }
    return parts
  }

  /// Decodes a part body according to its Content-Transfer-Encoding header.
  static func decodeBody(_ part: Part) -> [UInt8] {
    switch (part.header("Content-Transfer-Encoding") ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
    case "base64":
      let s = String(decoding: part.body.filter { !($0 == 10 || $0 == 13 || $0 == 32 || $0 == 9) }, as: UTF8.self)
      return Data(base64Encoded: s, options: .ignoreUnknownCharacters).map { [UInt8]($0) } ?? part.body
    case "quoted-printable":
      return quotedPrintable(part.body)
    default:
      return part.body
    }
  }

  static func quotedPrintable(_ b: [UInt8]) -> [UInt8] {
    func hex(_ c: UInt8) -> UInt8? {
      switch c {
      case 48...57: return c - 48
      case 65...70: return c - 55
      case 97...102: return c - 87
      default: return nil
      }
    }
    var out: [UInt8] = []
    var i = 0
    while i < b.count {
      let c = b[i]
      if c == 61 {  // =
        if i + 1 < b.count, b[i + 1] == 10 {
          i += 2
          continue
        }
        if i + 2 < b.count, b[i + 1] == 13, b[i + 2] == 10 {
          i += 3
          continue
        }
        if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
          out.append(h << 4 | l)
          i += 3
          continue
        }
      }
      out.append(c)
      i += 1
    }
    return out
  }

  static func string(_ bytes: [UInt8], charset: String?) -> String {
    if let cs = charset {
      let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
      if cf != kCFStringEncodingInvalidId {
        let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        if let s = String(data: Data(bytes), encoding: enc) { return s }
      }
    }
    if let s = String(data: Data(bytes), encoding: .utf8) { return s }
    return String(data: Data(bytes), encoding: .isoLatin1) ?? ""
  }

  /// Returns the first non-attachment text/plain and text/html bodies.
  static func bodies(_ raw: String) -> (text: String?, html: String?) {
    var text: String?
    var html: String?
    func walk(_ p: Part) {
      if !p.children.isEmpty {
        p.children.forEach(walk)
        return
      }
      guard !p.isAttachment else { return }
      let ct = p.contentType
      if ct.type == "text/plain", text == nil { text = string(decodeBody(p), charset: ct.params["charset"]) }
      if ct.type == "text/html", html == nil { html = string(decodeBody(p), charset: ct.params["charset"]) }
    }
    walk(parse(Array(raw.utf8)))
    return (text, html)
  }
}
