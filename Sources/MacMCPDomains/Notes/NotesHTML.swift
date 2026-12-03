import Foundation

/// Converts between Apple Notes HTML bodies, Markdown, and plain text.
///
/// Notes stores content line by line: each line is a `<div>`, blank lines are `<div><br></div>`, and the first line is the title (`<h1>`).
/// Markdown conversion preserves this 1-to-1 line mapping without merging adjacent lines into paragraphs.
/// Supports headings, lists (including nested), bold, italic, strikethrough, links, inline code, code blocks, blockquotes, and tables;
/// unconvertible elements such as images, attachments, and drawings are replaced with placeholders and emit warnings.
enum NotesHTML {

  // MARK: - DOM

  final class Node {
    /// nil indicates a text node.
    let tag: String?
    var text: String
    var attrs: [String: String]
    var children: [Node] = []
    weak var parent: Node?

    init(tag: String?, text: String = "", attrs: [String: String] = [:]) {
      self.tag = tag
      self.text = text
      self.attrs = attrs
    }

    var isText: Bool { tag == nil }
  }

  static let voidTags: Set<String> = [
    "br", "img", "hr", "meta", "link", "input", "col", "wbr", "source", "area", "base", "embed", "param", "track",
  ]
  static let rawTextTags: Set<String> = ["script", "style", "title", "textarea"]
  static let skipTags: Set<String> = ["head", "style", "script", "title", "meta", "link", "template"]
  static let blockTags: Set<String> = [
    "div", "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "pre", "blockquote", "table", "thead", "tbody",
    "tfoot", "tr", "td", "th", "hr", "html", "body", "section", "article", "header", "footer", "main", "nav", "aside",
    "figure", "figcaption", "dl", "dt", "dd", "center", "address", "caption",
  ]

  /// Lenient HTML parser: ignores mismatched closing tags and auto-closes unclosed tags when their parent ends.
  static func parse(_ html: String) -> Node {
    let root = Node(tag: "#root")
    var stack: [Node] = [root]
    let s = Array(html.unicodeScalars)
    var i = 0
    var buf = String.UnicodeScalarView()

    func append(_ n: Node) {
      n.parent = stack.last
      stack.last!.children.append(n)
    }
    func flushText() {
      guard !buf.isEmpty else { return }
      append(Node(tag: nil, text: decodeEntities(String(buf))))
      buf.removeAll()
    }
    func closeImplied(_ name: String, boundary: Set<String>) {
      var k = stack.count - 1
      while k > 0 {
        let t = stack[k].tag ?? ""
        if t == name {
          stack.removeSubrange(k...)
          return
        }
        if boundary.contains(t) { return }
        k -= 1
      }
    }
    func open(_ name: String, _ attrs: [String: String], selfClosing: Bool) {
      switch name {
      case "li": closeImplied("li", boundary: ["ul", "ol"])
      case "td", "th":
        closeImplied("td", boundary: ["tr", "table"])
        closeImplied("th", boundary: ["tr", "table"])
      case "tr": closeImplied("tr", boundary: ["table", "tbody", "thead", "tfoot"])
      default: break
      }
      if blockTags.contains(name) { closeImplied("p", boundary: ["div", "li", "td", "th", "blockquote", "body"]) }
      let n = Node(tag: name, attrs: attrs)
      append(n)
      if !selfClosing && !voidTags.contains(name) { stack.append(n) }
    }
    func close(_ name: String) {
      if voidTags.contains(name) {
        if name == "br" { append(Node(tag: "br")) }
        return
      }
      guard let k = stack.lastIndex(where: { $0.tag == name }), k > 0 else { return }
      stack.removeSubrange(k...)
    }
    func isAlpha(_ c: Unicode.Scalar) -> Bool { (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") }
    func isNameChar(_ c: Unicode.Scalar) -> Bool { isAlpha(c) || (c >= "0" && c <= "9") || c == "-" || c == ":" || c == "_" }
    func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\n" || c == "\t" || c == "\r" || c == "\u{0C}" }
    func find(_ pat: String, from: Int, caseInsensitive: Bool = false) -> Int? {
      let p = Array((caseInsensitive ? pat.lowercased() : pat).unicodeScalars)
      guard !p.isEmpty, from <= s.count - p.count else { return nil }
      var k = from
      while k <= s.count - p.count {
        var ok = true
        for m in 0..<p.count {
          var c = s[k + m]
          if caseInsensitive, c >= "A" && c <= "Z" { c = Unicode.Scalar(c.value + 32)! }
          if c != p[m] {
            ok = false
            break
          }
        }
        if ok { return k }
        k += 1
      }
      return nil
    }

    while i < s.count {
      let c = s[i]
      guard c == "<", i + 1 < s.count else {
        buf.append(c)
        i += 1
        continue
      }
      let n1 = s[i + 1]
      if n1 == "!" || n1 == "?" {
        flushText()
        if find("<!--", from: i) == i {
          i = find("-->", from: i + 4).map { $0 + 3 } ?? s.count
        } else {
          i = find(">", from: i).map { $0 + 1 } ?? s.count
        }
        continue
      }
      if n1 == "/" {
        var j = i + 2
        var name = String.UnicodeScalarView()
        while j < s.count, isNameChar(s[j]) {
          name.append(s[j])
          j += 1
        }
        if name.isEmpty {
          buf.append(c)
          i += 1
          continue
        }
        flushText()
        i = find(">", from: j).map { $0 + 1 } ?? s.count
        close(String(name).lowercased())
        continue
      }
      guard isAlpha(n1) else {
        buf.append(c)
        i += 1
        continue
      }
      flushText()
      var j = i + 1
      var nameView = String.UnicodeScalarView()
      while j < s.count, isNameChar(s[j]) {
        nameView.append(s[j])
        j += 1
      }
      let name = String(nameView).lowercased()
      var attrs: [String: String] = [:]
      var selfClosing = false
      while j < s.count {
        while j < s.count, isSpace(s[j]) { j += 1 }
        guard j < s.count else { break }
        if s[j] == ">" {
          j += 1
          break
        }
        if s[j] == "/" {
          j += 1
          while j < s.count, isSpace(s[j]) { j += 1 }
          if j < s.count, s[j] == ">" { selfClosing = true }
          continue
        }
        var an = String.UnicodeScalarView()
        while j < s.count, !isSpace(s[j]), s[j] != "=", s[j] != ">", s[j] != "/" {
          an.append(s[j])
          j += 1
        }
        if an.isEmpty {
          j += 1
          continue
        }
        while j < s.count, isSpace(s[j]) { j += 1 }
        var av = String.UnicodeScalarView()
        if j < s.count, s[j] == "=" {
          j += 1
          while j < s.count, isSpace(s[j]) { j += 1 }
          if j < s.count, s[j] == "\"" || s[j] == "'" {
            let q = s[j]
            j += 1
            while j < s.count, s[j] != q {
              av.append(s[j])
              j += 1
            }
            j += 1
          } else {
            while j < s.count, !isSpace(s[j]), s[j] != ">" {
              av.append(s[j])
              j += 1
            }
          }
        }
        attrs[String(an).lowercased()] = decodeEntities(String(av))
      }
      i = min(j, s.count)
      open(name, attrs, selfClosing: selfClosing)
      if rawTextTags.contains(name) && !selfClosing {
        // Skip raw contents verbatim and let the matching closing tag close the element
        i = find("</" + name, from: i, caseInsensitive: true) ?? s.count
      }
    }
    flushText()
    return root
  }

  static let namedEntities: [String: String] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "ndash": "–", "mdash": "—",
    "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "trade": "™",
    "middot": "·", "bull": "•", "times": "×", "divide": "÷", "laquo": "«", "raquo": "»", "euro": "€", "yen": "¥",
    "pound": "£", "cent": "¢", "deg": "°", "shy": "\u{00AD}", "zwj": "\u{200D}", "zwnj": "\u{200C}",
    "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}",
  ]

  static func decodeEntities(_ s: String) -> String {
    guard s.contains("&") else { return s }
    var out = ""
    var i = s.startIndex
    while i < s.endIndex {
      let c = s[i]
      guard c == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") else {
        out.append(c)
        i = s.index(after: i)
        continue
      }
      let name = String(s[s.index(after: i)..<semi])
      var rep: String?
      if name.hasPrefix("#") {
        let num = name.dropFirst()
        let v: UInt32? =
          num.hasPrefix("x") || num.hasPrefix("X") ? UInt32(num.dropFirst(), radix: 16) : UInt32(num, radix: 10)
        if let v, let u = Unicode.Scalar(v) { rep = String(Character(u)) }
      } else {
        rep = namedEntities[name]
      }
      if let rep {
        out += rep
        i = s.index(after: semi)
      } else {
        out.append(c)
        i = s.index(after: i)
      }
    }
    return out
  }

  static func escape(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    for c in s {
      switch c {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      default: out.append(c)
      }
    }
    return out
  }

  // MARK: - Plain Text

  /// Extracts text content from a node, inserting line breaks around `<br>` and block elements.
  static func text(of node: Node) -> String {
    if node.isText { return node.text }
    let tag = node.tag ?? ""
    if tag == "br" { return "\n" }
    if skipTags.contains(tag) { return "" }
    let inner = node.children.map(text(of:)).joined()
    return blockTags.contains(tag) ? "\n" + inner + "\n" : inner
  }

  /// Extracts plain text from HTML (used to verify writes).
  static func plainText(_ html: String) -> String { text(of: parse(html)) }

  /// Keeps only letters and digits (lowercased) for lenient comparison ignoring whitespace, punctuation, and list markers.
  static func squeezed(_ s: String) -> String {
    String(s.filter { $0.isLetter || $0.isNumber }).lowercased()
  }

  /// Returns the first block containing non-whitespace text (the title line).
  static func firstContentBlock(_ root: Node) -> Node? {
    func firstText(_ n: Node) -> Node? {
      if n.isText { return n.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : n }
      if skipTags.contains(n.tag ?? "") { return nil }
      for c in n.children { if let t = firstText(c) { return t } }
      return nil
    }
    guard let t = firstText(root) else { return nil }
    var n: Node? = t.parent
    while let cur = n, let tag = cur.tag, !blockTags.contains(tag) || ["html", "body"].contains(tag) {
      if tag == "#root" || tag == "body" || tag == "html" { return nil }
      n = cur.parent
    }
    return n
  }

  static func firstBlockText(_ html: String) -> String? {
    firstContentBlock(parse(html)).map { text(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
  }

  static func sameText(_ a: String, _ b: String) -> Bool {
    let na = a.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    let nb = b.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return na == nb
  }

  // MARK: - Body Composition

  static func titleHTML(_ title: String) -> String { "<div><h1>\(escape(title))</h1></div>" }

  /// Prepends a title block to `content` unless its first block already matches `title`.
  static func composeBody(title: String, content: String) -> String {
    if let first = firstBlockText(content), sameText(first, title) { return content }
    return titleHTML(title) + content
  }

  /// Appends HTML to the end of the body (before `</body>` if present).
  static func appending(_ html: String, _ insert: String) -> String {
    if let r = html.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
      return String(html[..<r.lowerBound]) + insert + String(html[r.lowerBound...])
    }
    return html + insert
  }

  /// Inserts HTML immediately after the first top-level block (the title line).
  static func insertingAfterFirstBlock(_ html: String, _ insert: String) -> String {
    var start = html.startIndex
    var end = html.endIndex
    if let b = html.range(of: "<body", options: .caseInsensitive), let gt = html[b.upperBound...].firstIndex(of: ">") {
      start = html.index(after: gt)
    }
    if let eb = html.range(of: "</body>", options: [.caseInsensitive, .backwards]), eb.lowerBound >= start {
      end = eb.lowerBound
    }
    func splice(_ at: String.Index) -> String { String(html[..<at]) + insert + String(html[at...]) }
    var i = start
    var depth = 0
    var opened = false
    while i < end {
      if html[i] == "<" {
        guard let gt = html[i..<end].firstIndex(of: ">") else { break }
        let inner = html[html.index(after: i)..<gt]
        i = html.index(after: gt)
        if inner.hasPrefix("!") || inner.hasPrefix("?") { continue }
        let closing = inner.hasPrefix("/")
        let name = inner.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter || $0.isNumber }).lowercased()
        if closing {
          depth -= 1
          if depth <= 0 && opened { return splice(i) }
        } else if !(inner.hasSuffix("/") || voidTags.contains(name)) {
          depth += 1
          opened = true
        }
      } else {
        if depth == 0 && !html[i].isWhitespace {
          return splice(html[i..<end].firstIndex(of: "<") ?? end)
        }
        i = html.index(after: i)
      }
    }
    return splice(end)
  }

  // MARK: - Plain Text -> HTML

  static func fromText(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.isEmpty ? "<div><br></div>" : "<div>\(escape(String($0)))</div>" }.joined()
  }

  // MARK: - Markdown -> HTML

  static func fromMarkdown(_ md: String) -> String {
    let lines = md.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    return blocksToHTML(lines)
  }

  static func leadingWidth(_ s: String) -> Int {
    var w = 0
    for c in s {
      if c == " " { w += 1 } else if c == "\t" { w += 4 } else { break }
    }
    return w
  }

  static func listItem(_ line: String) -> (indent: Int, ordered: Bool, number: Int, text: String)? {
    let indent = leadingWidth(line)
    let rest = line.drop(while: { $0 == " " || $0 == "\t" })
    if let f = rest.first, "-*+".contains(f) {
      let after = rest.dropFirst()
      guard let sp = after.first, sp == " " || sp == "\t" else {
        if after.isEmpty { return (indent, false, 0, "") }
        return nil
      }
      return (indent, false, 0, String(after.drop(while: { $0 == " " || $0 == "\t" })))
    }
    let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
    guard !digits.isEmpty, digits.count <= 9 else { return nil }
    let after = rest.dropFirst(digits.count)
    guard let d = after.first, d == "." || d == ")" else { return nil }
    let tail = after.dropFirst()
    guard tail.isEmpty || tail.first == " " || tail.first == "\t" else { return nil }
    return (indent, true, Int(digits) ?? 1, String(tail.drop(while: { $0 == " " || $0 == "\t" })))
  }

  static func isRule(_ line: String) -> Bool {
    let t = line.filter { $0 != " " && $0 != "\t" }
    guard t.count >= 3, let c = t.first, "-*_".contains(c) else { return false }
    return t.allSatisfy { $0 == c } && leadingWidth(line) < 4
  }

  static func heading(_ line: String) -> (Int, String)? {
    guard leadingWidth(line) < 4 else { return nil }
    let t = line.drop(while: { $0 == " " })
    let hashes = t.prefix(while: { $0 == "#" })
    guard (1...6).contains(hashes.count) else { return nil }
    let rest = t.dropFirst(hashes.count)
    guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
    var text = rest.trimmingCharacters(in: .whitespaces)
    // Trailing # sequence
    if let r = text.range(of: #"\s+#+$"#, options: .regularExpression) { text = String(text[..<r.lowerBound]) }
    else if text.allSatisfy({ $0 == "#" }) { text = "" }
    return (hashes.count, text)
  }

  static func tableCells(_ line: String) -> [String] {
    var t = line.trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("|") { t.removeFirst() }
    if t.hasSuffix("|") && !t.hasSuffix("\\|") { t.removeLast() }
    var cells: [String] = []
    var cur = ""
    var prev: Character = " "
    for c in t {
      if c == "|" && prev != "\\" {
        cells.append(cur)
        cur = ""
      } else if c == "|" {
        cur.removeLast()
        cur.append(c)
      } else {
        cur.append(c)
      }
      prev = c
    }
    cells.append(cur)
    return cells.map { $0.trimmingCharacters(in: .whitespaces) }
  }

  static func isTableSeparator(_ line: String) -> Bool {
    guard line.contains("-") else { return false }
    let cells = tableCells(line)
    return !cells.isEmpty
      && cells.allSatisfy { c in
        let core = c.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return !core.isEmpty && core.allSatisfy { $0 == "-" }
      }
  }

  static func fence(_ line: String) -> (Character, Int)? {
    guard leadingWidth(line) < 4 else { return nil }
    let t = line.drop(while: { $0 == " " })
    guard let c = t.first, c == "`" || c == "~" else { return nil }
    let n = t.prefix(while: { $0 == c }).count
    guard n >= 3 else { return nil }
    if c == "`" && t.dropFirst(n).contains("`") { return nil }
    return (c, n)
  }

  static func codeLineHTML(_ line: String) -> String {
    if line.isEmpty { return "<div><tt><br></tt></div>" }
    let body = escape(line).replacingOccurrences(of: "\t", with: "    ").replacingOccurrences(of: " ", with: "&nbsp;")
    return "<div><tt>\(body)</tt></div>"
  }

  static func blocksToHTML(_ lines: [String]) -> String {
    var out = ""
    var i = 0
    while i < lines.count {
      let line = lines[i]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if let (fc, fn) = fence(line) {
        var j = i + 1
        var code: [String] = []
        while j < lines.count {
          if let (c2, n2) = fence(lines[j]), c2 == fc, n2 >= fn,
            lines[j].trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == fc })
          {
            break
          }
          code.append(lines[j])
          j += 1
        }
        out += code.map(codeLineHTML).joined()
        i = min(j + 1, lines.count)
        continue
      }
      if trimmed.isEmpty {
        out += "<div><br></div>"
        i += 1
        continue
      }
      if let (level, text) = heading(line) {
        let inner = inlineToHTML(text)
        out += level <= 3 ? "<div><h\(level)>\(inner)</h\(level)></div>" : "<div><b>\(inner)</b></div>"
        i += 1
        continue
      }
      if isRule(line) {
        out += "<div><hr></div>"
        i += 1
        continue
      }
      if trimmed.hasPrefix(">") {
        var quoted: [String] = []
        var j = i
        while j < lines.count {
          let t = lines[j].trimmingCharacters(in: .whitespaces)
          guard t.hasPrefix(">") else { break }
          var rest = t.dropFirst()
          if rest.first == " " { rest = rest.dropFirst() }
          quoted.append(String(rest))
          j += 1
        }
        out += "<blockquote>" + blocksToHTML(quoted) + "</blockquote>"
        i = j
        continue
      }
      if line.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
        var rows: [[String]] = [tableCells(line)]
        var j = i + 2
        while j < lines.count, lines[j].contains("|"), !lines[j].trimmingCharacters(in: .whitespaces).isEmpty {
          rows.append(tableCells(lines[j]))
          j += 1
        }
        out += "<table><tbody>"
        for (r, row) in rows.enumerated() {
          out += "<tr>"
          for cell in row {
            let inner = inlineToHTML(cell)
            out += r == 0 ? "<td><b>\(inner)</b></td>" : "<td>\(inner)</td>"
          }
          out += "</tr>"
        }
        out += "</tbody></table>"
        i = j
        continue
      }
      if listItem(line) != nil {
        var items: [(indent: Int, ordered: Bool, number: Int, text: String)] = []
        var j = i
        while j < lines.count, let it = listItem(lines[j]), !isRule(lines[j]) {
          items.append(it)
          j += 1
        }
        out += listHTML(items)
        i = j
        continue
      }
      var para = line.trimmingCharacters(in: .whitespaces)
      // Trailing backslash marks a hard line break; Notes already stores line by line, so strip it
      while para.hasSuffix("\\") && !para.hasSuffix("\\\\") { para.removeLast() }
      out += "<div>\(inlineToHTML(para))</div>"
      i += 1
    }
    return out
  }

  static func listHTML(_ items: [(indent: Int, ordered: Bool, number: Int, text: String)]) -> String {
    var out = ""
    var stack: [(indent: Int, tag: String)] = []
    func openList(_ it: (indent: Int, ordered: Bool, number: Int, text: String)) {
      let tag = it.ordered ? "ol" : "ul"
      out += it.ordered && it.number != 1 ? "<ol start=\"\(it.number)\">" : "<\(tag)>"
      stack.append((it.indent, tag))
    }
    for it in items {
      let tag = it.ordered ? "ol" : "ul"
      if let last = stack.last, it.indent > last.indent {
        openList(it)
      } else {
        while let last = stack.last, it.indent < last.indent, stack.count > 1 {
          out += "</li></\(last.tag)>"
          stack.removeLast()
        }
        if let last = stack.last {
          out += "</li>"
          if last.tag != tag {
            out += "</\(last.tag)>"
            stack.removeLast()
            openList(it)
          }
        } else {
          openList(it)
        }
      }
      out += "<li>" + inlineToHTML(it.text)
    }
    while let last = stack.popLast() { out += "</li></\(last.tag)>" }
    return out
  }

  // MARK: Inline

  static let asciiPunct = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")

  static func inlineToHTML(_ s: String) -> String {
    inlineRange(Array(s), 0, s.count)
  }

  private static func inlineRange(_ c: [Character], _ from: Int, _ to: Int) -> String {
    var out = ""
    var i = from
    func isWS(_ k: Int) -> Bool { k < from || k >= to || c[k].isWhitespace }
    func isWord(_ k: Int) -> Bool { k >= from && k < to && (c[k].isLetter || c[k].isNumber) }
    func run(_ k: Int, _ ch: Character) -> Int {
      var n = 0
      while k + n < to, c[k + n] == ch { n += 1 }
      return n
    }
    /// Finds the closing delimiter index matching an opening run of length `n`.
    func closing(_ ch: Character, _ n: Int, after start: Int) -> Int? {
      var k = start
      while k < to {
        if c[k] == "\\" {
          k += 2
          continue
        }
        if c[k] == "`" {
          let m = run(k, "`")
          if let e = codeEnd(k + m, m) {
            k = e + m
            continue
          }
          k += m
          continue
        }
        if c[k] == ch {
          let m = run(k, ch)
          if m == n, !isWS(k - 1), ch != "_" || !isWord(k + m) { return k }
          k += m
          continue
        }
        k += 1
      }
      return nil
    }
    func codeEnd(_ start: Int, _ n: Int) -> Int? {
      var k = start
      while k < to {
        if c[k] == "`" {
          let m = run(k, "`")
          if m == n { return k }
          k += m
        } else {
          k += 1
        }
      }
      return nil
    }
    /// Parses `[text](url)` and returns (textEnd, url, fullEnd).
    func link(_ open: Int) -> (Int, String, Int)? {
      var depth = 0
      var k = open
      var close: Int?
      while k < to {
        if c[k] == "\\" {
          k += 2
          continue
        }
        if c[k] == "[" { depth += 1 }
        if c[k] == "]" {
          depth -= 1
          if depth == 0 {
            close = k
            break
          }
        }
        k += 1
      }
      guard let close, close + 1 < to, c[close + 1] == "(" else { return nil }
      var j = close + 2
      var url = ""
      if j < to, c[j] == "<" {
        j += 1
        while j < to, c[j] != ">" {
          url.append(c[j])
          j += 1
        }
        j += 1
      } else {
        var paren = 0
        while j < to, !c[j].isWhitespace {
          if c[j] == "(" { paren += 1 }
          if c[j] == ")" {
            if paren == 0 { break }
            paren -= 1
          }
          url.append(c[j])
          j += 1
        }
      }
      // Optional link title
      while j < to, c[j] != ")" { j += 1 }
      guard j < to else { return nil }
      return (close, url, j + 1)
    }

    while i < to {
      let ch = c[i]
      if ch == "\\", i + 1 < to, asciiPunct.contains(c[i + 1]) {
        out += escape(String(c[i + 1]))
        i += 2
        continue
      }
      if ch == "`" {
        let n = run(i, "`")
        if let e = codeEnd(i + n, n) {
          var code = String(c[(i + n)..<e])
          if code.count >= 2, code.first == " ", code.last == " ", code.contains(where: { $0 != " " }) {
            code = String(code.dropFirst().dropLast())
          }
          out += "<tt>\(escape(code))</tt>"
          i = e + n
        } else {
          out += String(repeating: "`", count: n)
          i += n
        }
        continue
      }
      if ch == "!", i + 1 < to, c[i + 1] == "[", let (close, url, end) = link(i + 1) {
        out += "<a href=\"\(escape(url))\">\(inlineRange(c, i + 2, close))</a>"
        i = end
        continue
      }
      if ch == "[", let (close, url, end) = link(i) {
        out += "<a href=\"\(escape(url))\">\(inlineRange(c, i + 1, close))</a>"
        i = end
        continue
      }
      if ch == "<" {
        var k = i + 1
        var url = ""
        while k < to, c[k] != ">", !c[k].isWhitespace, c[k] != "<" {
          url.append(c[k])
          k += 1
        }
        if k < to, c[k] == ">", url.range(of: #"^([A-Za-z][A-Za-z0-9+.-]{1,31}:|[^@\s]+@[^@\s]+\.)"#, options: .regularExpression) != nil {
          let href = url.contains(":") ? url : "mailto:" + url
          out += "<a href=\"\(escape(href))\">\(escape(url))</a>"
          i = k + 1
          continue
        }
      }
      if ch == "~", run(i, "~") == 2, !isWS(i + 2), let e = closing("~", 2, after: i + 2) {
        out += "<strike>\(inlineRange(c, i + 2, e))</strike>"
        i = e + 2
        continue
      }
      if ch == "*" || ch == "_" {
        let n = run(i, ch)
        let leftOK = !isWS(i + n) && (ch == "*" || !isWord(i - 1))
        if leftOK, n <= 3, let e = closing(ch, n, after: i + n) {
          let inner = inlineRange(c, i + n, e)
          switch n {
          case 1: out += "<i>\(inner)</i>"
          case 2: out += "<b>\(inner)</b>"
          default: out += "<b><i>\(inner)</i></b>"
          }
          i = e + n
          continue
        }
        out += String(repeating: String(ch), count: n)
        i += n
        continue
      }
      out += escape(String(ch))
      i += 1
    }
    return out
  }

  // MARK: - HTML -> Markdown

  struct Markdown {
    var markdown: String
    var warnings: [String]
  }

  /// Converts note HTML to Markdown. If `dropTitle` is provided and matches the first block, strips that leading title block.
  static func toMarkdown(_ html: String, dropTitle: String? = nil) -> Markdown {
    let root = parse(html)
    if let title = dropTitle, let first = firstContentBlock(root),
      sameText(text(of: first).trimmingCharacters(in: .whitespacesAndNewlines), title),
      let parent = first.parent
    {
      parent.children.removeAll { $0 === first }
    }
    var w = MarkdownWriter()
    var lines = w.blocks(root.children)
    lines = lines.map { l in
      var t = l
      while let last = t.last, last == " " || last == "\t" { t.removeLast() }
      return t
    }
    while lines.first?.isEmpty == true { lines.removeFirst() }
    while lines.last?.isEmpty == true { lines.removeLast() }
    return Markdown(markdown: lines.joined(separator: "\n"), warnings: w.warnings)
  }

  struct MarkdownWriter {
    var warnings: [String] = []

    mutating func warn(_ s: String) { if !warnings.contains(s) { warnings.append(s) } }

    static func isList(_ n: Node) -> Bool { n.tag == "ul" || n.tag == "ol" }

    static func isInline(_ n: Node) -> Bool {
      guard let tag = n.tag else { return true }
      return !blockTags.contains(tag) && !skipTags.contains(tag)
    }

    /// Returns true if the block consists solely of monospaced text (a Notes "Monostyled" line).
    static func isCodeLine(_ n: Node) -> Bool {
      guard n.tag == "div" || n.tag == "p" else { return false }
      var sawMono = false
      func walk(_ x: Node, inMono: Bool) -> Bool {
        if x.isText { return inMono || x.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let tag = x.tag ?? ""
        if tag == "br" { return true }
        if blockTags.contains(tag) && tag != "div" && tag != "p" { return false }
        let mono = inMono || ["tt", "code", "kbd", "samp", "pre"].contains(tag)
        if mono && !inMono { sawMono = true }
        return x.children.allSatisfy { walk($0, inMono: mono) }
      }
      return walk(n, inMono: false) && sawMono
    }

    mutating func blocks(_ nodes: [Node]) -> [String] {
      var lines: [String] = []
      var run: [Node] = []
      var code: [String] = []

      func flushCode() {
        guard !code.isEmpty else { return }
        let fenceLen = max(3, (code.map { MarkdownWriter.longestRun($0, "`") }.max() ?? 0) + 1)
        let fence = String(repeating: "`", count: fenceLen)
        lines.append(fence)
        lines += code
        lines.append(fence)
        code = []
      }
      func flushRun(_ w: inout MarkdownWriter) {
        guard !run.isEmpty else { return }
        let hasBreak = run.contains { $0.tag == "br" }
        var t = w.inline(run)
        run = []
        if t.hasSuffix("\n") { t.removeLast() }
        if t.trimmingCharacters(in: .whitespaces).isEmpty {
          if hasBreak { lines.append("") }
          return
        }
        for part in t.split(separator: "\n", omittingEmptySubsequences: false) {
          lines.append(MarkdownWriter.escapeLineStart(part.trimmingCharacters(in: .whitespaces)))
        }
      }

      for n in nodes {
        if MarkdownWriter.isInline(n) {
          if !code.isEmpty, n.isText, n.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
          flushCode()
          run.append(n)
          continue
        }
        flushRun(&self)
        let tag = n.tag ?? ""
        if MarkdownWriter.isCodeLine(n) {
          let t = text(of: n).replacingOccurrences(of: "\u{00A0}", with: " ")
          var parts = t.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
          while parts.first?.isEmpty == true && parts.count > 1 { parts.removeFirst() }
          while parts.last?.isEmpty == true && parts.count > 1 { parts.removeLast() }
          code += parts
          continue
        }
        flushCode()
        switch tag {
        case "h1", "h2", "h3", "h4", "h5", "h6":
          let level = Int(String(tag.dropFirst())) ?? 1
          let t = inline(n.children).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
          if !t.isEmpty { lines.append(String(repeating: "#", count: level) + " " + t) }
        case "ul", "ol":
          lines += list(n, indent: "")
        case "li":
          let wrapper = Node(tag: "ul")
          wrapper.children = [n]
          lines += list(wrapper, indent: "")
        case "pre":
          var t = text(of: n).replacingOccurrences(of: "\u{00A0}", with: " ")
          if t.hasPrefix("\n") { t.removeFirst() }
          if t.hasSuffix("\n") { t.removeLast() }
          code += t.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
          flushCode()
        case "blockquote":
          var sub = blocks(n.children)
          while sub.first?.isEmpty == true { sub.removeFirst() }
          while sub.last?.isEmpty == true { sub.removeLast() }
          lines += sub.map { $0.isEmpty ? ">" : "> " + $0 }
        case "table":
          lines += table(n)
        case "hr":
          lines.append("---")
        case "p":
          lines += blocks(n.children)
          lines.append("")
        default:
          lines += blocks(n.children)
        }
      }
      flushRun(&self)
      flushCode()
      return lines
    }

    mutating func list(_ node: Node, indent: String) -> [String] {
      let ordered = node.tag == "ol"
      var num = Int(node.attrs["start"] ?? "") ?? 1
      var out: [String] = []
      var lastWidth = 2
      for c in node.children {
        guard let tag = c.tag else {
          let t = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
          if !t.isEmpty { out.append(indent + "- " + MarkdownWriter.escapeText(t)) }
          continue
        }
        if tag == "li" {
          let marker = ordered ? "\(num). " : "- "
          num += 1
          lastWidth = marker.count
          let pad = String(repeating: " ", count: marker.count)
          var sub = blocks(c.children.filter { !MarkdownWriter.isList($0) })
          while sub.first?.isEmpty == true { sub.removeFirst() }
          while sub.last?.isEmpty == true { sub.removeLast() }
          if sub.isEmpty { sub = [""] }
          out.append(indent + marker + sub[0])
          for l in sub.dropFirst() { out.append(l.isEmpty ? "" : indent + pad + l) }
          for nested in c.children where MarkdownWriter.isList(nested) {
            out += list(nested, indent: indent + pad)
          }
        } else if MarkdownWriter.isList(c) {
          out += list(c, indent: indent + String(repeating: " ", count: lastWidth))
        } else {
          for l in blocks([c]) where !l.isEmpty { out.append(indent + "- " + l) }
        }
      }
      return out
    }

    mutating func table(_ node: Node) -> [String] {
      warn("Tables were converted to Markdown tables; merged cells and styling may be lost.")
      var rows: [Node] = []
      func collect(_ n: Node) {
        for c in n.children {
          if c.tag == "tr" { rows.append(c) } else if c.tag != "table" { collect(c) }
        }
      }
      collect(node)
      var cells: [[String]] = rows.map { r in
        r.children.filter { $0.tag == "td" || $0.tag == "th" }.map { cell in
          var t = inline(cell.children).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
          t = t.replacingOccurrences(of: "|", with: "\\|")
          return t
        }
      }
      guard let cols = cells.map(\.count).max(), cols > 0 else { return [] }
      cells = cells.map { $0 + Array(repeating: "", count: cols - $0.count) }
      // Strip outer ** from bold header cells (the format emitted by this converter)
      cells[0] = cells[0].map { c in
        c.hasPrefix("**") && c.hasSuffix("**") && c.count > 4 ? String(c.dropFirst(2).dropLast(2)) : c
      }
      var out = ["| " + cells[0].joined(separator: " | ") + " |"]
      out.append("|" + Array(repeating: " --- ", count: cols).joined(separator: "|") + "|")
      for r in cells.dropFirst() { out.append("| " + r.joined(separator: " | ") + " |") }
      return out
    }

    mutating func inline(_ nodes: [Node]) -> String {
      var s = ""
      for n in nodes { s += inlineNode(n) }
      return s
    }

    mutating func inlineNode(_ n: Node) -> String {
      guard let tag = n.tag else {
        let collapsed = n.text.replacingOccurrences(of: #"[ \t\n\r\f]+"#, with: " ", options: .regularExpression)
        return MarkdownWriter.escapeText(collapsed).replacingOccurrences(of: "\u{00A0}", with: " ")
      }
      switch tag {
      case "br": return "\n"
      case "b", "strong": return MarkdownWriter.wrap("**", inline(n.children))
      case "i", "em": return MarkdownWriter.wrap("*", inline(n.children))
      case "strike", "s", "del": return MarkdownWriter.wrap("~~", inline(n.children))
      case "tt", "code", "kbd", "samp": return MarkdownWriter.codeSpan(text(of: n))
      case "a":
        let content = inline(n.children).trimmingCharacters(in: .whitespaces)
        guard let href = n.attrs["href"], !href.isEmpty else { return content }
        let url = MarkdownWriter.formatURL(href)
        if content.isEmpty || content == MarkdownWriter.escapeText(href) { return "<\(href)>" }
        return "[\(content)](\(url))"
      case "span":
        let style = (n.attrs["style"] ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        if style.contains("monospace") || style.contains("courier") || style.contains("menlo") {
          return MarkdownWriter.codeSpan(text(of: n))
        }
        var t = inline(n.children)
        if style.range(of: #"font-weight:(bold|[6-9]00)"#, options: .regularExpression) != nil {
          t = MarkdownWriter.wrap("**", t)
        }
        if style.contains("font-style:italic") { t = MarkdownWriter.wrap("*", t) }
        if style.contains("line-through") { t = MarkdownWriter.wrap("~~", t) }
        return t
      case "img":
        let src = n.attrs["src"] ?? ""
        if src.isEmpty || src.hasPrefix("data:") {
          warn("Images in the note body cannot be converted to Markdown and were replaced with [image]; use format: html for raw content.")
          return "[image]"
        }
        return "![\(MarkdownWriter.escapeText(n.attrs["alt"] ?? ""))](\(MarkdownWriter.formatURL(src)))"
      case "object", "embed", "iframe", "video", "audio", "canvas", "svg", "attachment":
        warn("Attachments, drawings, and other embedded objects cannot be converted to Markdown and were replaced with [attachment]; see attachments for details.")
        return "[attachment]"
      case "input":
        if (n.attrs["type"] ?? "").lowercased() == "checkbox" { return n.attrs["checked"] != nil ? "[x] " : "[ ] " }
        return ""
      default:
        if skipTags.contains(tag) { return "" }
        if blockTags.contains(tag) { return blocks(n.children).joined(separator: "\n") }
        return inline(n.children)
      }
    }

    static func longestRun(_ s: String, _ ch: Character) -> Int {
      var best = 0
      var cur = 0
      for c in s {
        if c == ch {
          cur += 1
          best = max(best, cur)
        } else {
          cur = 0
        }
      }
      return best
    }

    static func codeSpan(_ raw: String) -> String {
      let t = raw.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\n", with: " ")
      if t.isEmpty { return "" }
      let fence = String(repeating: "`", count: longestRun(t, "`") + 1)
      let pad = t.hasPrefix("`") || t.hasSuffix("`") ? " " : ""
      return fence + pad + t + pad + fence
    }

    /// Wraps content in emphasis markers tightly around non-whitespace text, moving edge spaces outside and wrapping line by line.
    static func wrap(_ marker: String, _ content: String) -> String {
      content.split(separator: "\n", omittingEmptySubsequences: false).map { part -> String in
        let s = String(part)
        let core = s.trimmingCharacters(in: .whitespaces)
        if core.isEmpty { return s }
        let lead = s.prefix(while: { $0 == " " || $0 == "\t" })
        let trail = String(s.reversed().prefix(while: { $0 == " " || $0 == "\t" }))
        return lead + marker + core + marker + trail
      }.joined(separator: "\n")
    }

    static func formatURL(_ href: String) -> String {
      href.replacingOccurrences(of: " ", with: "%20").replacingOccurrences(of: "(", with: "%28")
        .replacingOccurrences(of: ")", with: "%29")
    }

    /// Escapes characters in text that could be interpreted as Markdown syntax.
    static func escapeText(_ s: String) -> String {
      let chars = Array(s)
      let hasLinkShape = s.contains("](")
      var out = ""
      for (k, c) in chars.enumerated() {
        switch c {
        case "\\", "*", "`":
          out += "\\" + String(c)
        case "_":
          let prevWord = k > 0 && (chars[k - 1].isLetter || chars[k - 1].isNumber)
          let nextWord = k + 1 < chars.count && (chars[k + 1].isLetter || chars[k + 1].isNumber)
          out += prevWord && nextWord ? "_" : "\\_"
        case "~":
          out += (k + 1 < chars.count && chars[k + 1] == "~") || (k > 0 && chars[k - 1] == "~") ? "\\~" : "~"
        case "[":
          out += hasLinkShape ? "\\[" : "["
        case "<":
          let next = k + 1 < chars.count ? chars[k + 1] : " "
          out += next.isLetter || next == "/" || next == "!" ? "\\<" : "<"
        default:
          out.append(c)
        }
      }
      return out
    }

    /// Escapes line-leading characters that could trigger headings, blockquotes, rules, or lists.
    static func escapeLineStart(_ line: String) -> String {
      guard let f = line.first else { return line }
      if f == "#" || f == ">" { return "\\" + line }
      if f == "-" || f == "+" {
        let rest = line.dropFirst()
        if rest.isEmpty || rest.first == " " { return "\\" + line }
        if f == "-", line.allSatisfy({ $0 == "-" }), line.count >= 3 { return "\\" + line }
      }
      let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
      if !digits.isEmpty {
        let rest = line.dropFirst(digits.count)
        if let d = rest.first, d == "." || d == ")", rest.dropFirst().isEmpty || rest.dropFirst().first == " " {
          return digits + "\\" + rest
        }
      }
      return line
    }
  }

  // MARK: - Tags

  /// Extracts inline #tags from note plain text (Notes stores tags as inline text).
  static func hashtags(_ text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}_#/&])#([\p{L}\p{N}_\-]+)"#) else { return [] }
    let ns = text as NSString
    var seen: [String] = []
    for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      let t = ns.substring(with: m.range(at: 1))
      if t.allSatisfy({ $0.isNumber }) { continue }
      if !seen.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) { seen.append(t) }
    }
    return seen
  }
}
