import Foundation
import JavaScriptCore
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

// MARK: - markdown → HTML

@Test func markdownHeadingsAndParagraphs() {
  let html = NotesHTML.fromMarkdown("# 标题\n## 小节\n#### 四级\n正文 a < b & c\n\n下一行")
  #expect(
    html
      == "<div><h1>标题</h1></div><div><h2>小节</h2></div><div><b>四级</b></div>"
      + "<div>正文 a &lt; b &amp; c</div><div><br></div><div>下一行</div>")
}

@Test func markdownInline() {
  #expect(NotesHTML.inlineToHTML("**粗** *斜* ***都*** ~~删~~") == "<b>粗</b> <i>斜</i> <b><i>都</i></b> <strike>删</strike>")
  #expect(NotesHTML.inlineToHTML("__粗__ _斜_") == "<b>粗</b> <i>斜</i>")
  #expect(NotesHTML.inlineToHTML("snake_case_name 和 2*3*4") == "snake_case_name 和 2<i>3</i>4")
  #expect(NotesHTML.inlineToHTML("a * b * c") == "a * b * c")
  #expect(NotesHTML.inlineToHTML("用 `a<b` 和 ``x ` y``") == "用 <tt>a&lt;b</tt> 和 <tt>x ` y</tt>")
  #expect(NotesHTML.inlineToHTML("`*不是斜体*`") == "<tt>*不是斜体*</tt>")
  #expect(
    NotesHTML.inlineToHTML("见 [**文档**](https://example.com/a?b=1&c=2) 和 <https://x.y>")
      == "见 <a href=\"https://example.com/a?b=1&amp;c=2\"><b>文档</b></a> 和 <a href=\"https://x.y\">https://x.y</a>")
  #expect(NotesHTML.inlineToHTML("[链接](https://e.com/a_(b))") == "<a href=\"https://e.com/a_(b)\">链接</a>")
  #expect(NotesHTML.inlineToHTML("\\*字面\\* \\[x\\]") == "*字面* [x]")
  #expect(NotesHTML.inlineToHTML("**没闭合") == "**没闭合")
  #expect(NotesHTML.inlineToHTML("\"引号\"") == "&quot;引号&quot;")
}

@Test func markdownLists() {
  let html = NotesHTML.fromMarkdown("- a\n- b\n  - b1\n  - b2\n- c\n\n1. 一\n2. 二")
  #expect(
    html
      == "<ul><li>a</li><li>b<ul><li>b1</li><li>b2</li></ul></li><li>c</li></ul>"
      + "<div><br></div><ol><li>一</li><li>二</li></ol>")
  #expect(NotesHTML.fromMarkdown("3. 三\n4. 四") == "<ol start=\"3\"><li>三</li><li>四</li></ol>")
  // Switching list types
  #expect(NotesHTML.fromMarkdown("- a\n1. b") == "<ul><li>a</li></ul><ol><li>b</li></ol>")
  // Horizontal rule is not a list
  #expect(NotesHTML.fromMarkdown("---") == "<div><hr></div>")
}

@Test func markdownCodeQuoteTable() {
  #expect(
    NotesHTML.fromMarkdown("```swift\nlet a = 1\n\n  b <c>\n```")
      == "<div><tt>let&nbsp;a&nbsp;=&nbsp;1</tt></div><div><tt><br></tt></div><div><tt>&nbsp;&nbsp;b&nbsp;&lt;c&gt;</tt></div>")
  #expect(NotesHTML.fromMarkdown("> 引用\n> **第二行**") == "<blockquote><div>引用</div><div><b>第二行</b></div></blockquote>")
  #expect(
    NotesHTML.fromMarkdown("| 名 | 值 |\n|---|:-:|\n| a | 1 |")
      == "<table><tbody><tr><td><b>名</b></td><td><b>值</b></td></tr><tr><td>a</td><td>1</td></tr></tbody></table>")
}

@Test func plainTextToHTML() {
  #expect(NotesHTML.fromText("a <b>\n\n*c*") == "<div>a &lt;b&gt;</div><div><br></div><div>*c*</div>")
}

// MARK: - HTML → markdown

let sampleNoteHTML = """
  <div><h1>购物清单</h1></div>
  <div>今天要买：</div>
  <ul>
  <li>牛奶 &amp; 面包</li>
  <li><b>鸡蛋</b><ul><li>土鸡蛋</li></ul></li>
  </ul>
  <div><br></div>
  <div>见 <a href="https://example.com">网站</a>，<i>别忘了</i> <strike>旧的</strike></div>
  <div><tt>let x = 1</tt></div>
  <div><tt>&nbsp; y</tt></div>
  <div>结尾<br></div>
  """

@Test func htmlToMarkdownNote() {
  let md = NotesHTML.toMarkdown(sampleNoteHTML, dropTitle: "购物清单")
  #expect(
    md.markdown == """
      今天要买：
      - 牛奶 & 面包
      - **鸡蛋**
        - 土鸡蛋

      见 [网站](https://example.com)，*别忘了* ~~旧的~~
      ```
      let x = 1
        y
      ```
      结尾
      """)
  #expect(md.warnings.isEmpty)
  // Preserves title as H1 when dropTitle is omitted
  #expect(NotesHTML.toMarkdown(sampleNoteHTML).markdown.hasPrefix("# 购物清单\n今天要买："))
}

@Test func htmlToMarkdownNotesStyleNestedListAndOrdered() {
  let md = NotesHTML.toMarkdown("<ol><li>一</li><ol><li>甲</li></ol><li>二</li></ol>").markdown
  #expect(md == "1. 一\n   1. 甲\n2. 二")
}

@Test func htmlToMarkdownWarnings() {
  let md = NotesHTML.toMarkdown(
    "<div>图<img src=\"data:image/png;base64,AAAA\"></div><div><object type=\"application/x-apple-msg-attachment\"></object></div>"
      + "<table><tr><td>a|b</td><td>c</td></tr><tr><td>1</td></tr></table>")
  #expect(md.markdown == "图[image]\n[attachment]\n| a\\|b | c |\n| --- | --- |\n| 1 |  |")
  #expect(md.warnings.count == 3)
}

@Test func htmlToMarkdownEscapes() {
  let md = NotesHTML.toMarkdown("<div># 不是标题</div><div>1. 不是列表</div><div>a*b* [x](y) snake_case _x_</div><div>- 横线</div>")
  #expect(md.markdown == "\\# 不是标题\n1\\. 不是列表\na\\*b\\* \\[x](y) snake_case \\_x\\_\n\\- 横线")
}

@Test func htmlParserTolerance() {
  // Unclosed/mismatched tags, comments, style blocks, entities, and attribute quoting styles
  let md = NotesHTML.toMarkdown(
    "<html><head><style>div{color:red}</style></head><body><!-- c --><div>a &lt;&#x4E2D;&#25991;&gt; &nope;</i>"
      + "<p>段<span style=\"font-weight: bold\">粗</span><span style='font-style:italic'>斜</span></body></html>")
  #expect(md.markdown == "a \\<中文> &nope;\n段**粗***斜*")
}

@Test func markdownRoundTrip() {
  let docs = [
    "第一行\n- 甲\n- **乙**\n  - 丙\n\n见 [链接](https://a.b/c) 和 `code`\n```\nx = 1\n```\n> 引用\n## 小节\n1. 一\n2. 二",
    "*斜* ~~删~~ snake_case\n\n\n两个空行之后",
  ]
  for d in docs {
    let back = NotesHTML.toMarkdown(NotesHTML.fromMarkdown(d)).markdown
    #expect(back == d)
  }
}

// MARK: - Body Composition & Splicing

@Test func composeAndSplice() {
  let content = NotesHTML.fromMarkdown("正文")
  #expect(NotesHTML.composeBody(title: "T <1>", content: content) == "<div><h1>T &lt;1&gt;</h1></div><div>正文</div>")
  // Content already begins with the title
  let withTitle = NotesHTML.fromMarkdown("# T\n正文")
  #expect(NotesHTML.composeBody(title: "T", content: withTitle) == withTitle)

  let body = "<div><h1>标题</h1></div><div>旧</div>"
  #expect(NotesHTML.insertingAfterFirstBlock(body, "<div>新</div>") == "<div><h1>标题</h1></div><div>新</div><div>旧</div>")
  #expect(NotesHTML.appending(body, "<div>新</div>") == body + "<div>新</div>")
  let wrapped = "<html><body><div>标题<br></div><div>旧</div></body></html>"
  #expect(
    NotesHTML.insertingAfterFirstBlock(wrapped, "<div>新</div>")
      == "<html><body><div>标题<br></div><div>新</div><div>旧</div></body></html>")
  #expect(NotesHTML.appending(wrapped, "<div>新</div>") == "<html><body><div>标题<br></div><div>旧</div><div>新</div></body></html>")
  #expect(NotesHTML.insertingAfterFirstBlock("只有文字", "<div>新</div>") == "只有文字<div>新</div>")
}

@Test func textHelpers() {
  #expect(NotesHTML.firstBlockText("<div><b>标题</b></div><div>x</div>") == "标题")
  #expect(NotesHTML.hashtags("今天 #工作 和 #生活_日常，不是#标签 也不是 #123 或 http://a/#frag #工作") == ["工作", "生活_日常"])
  #expect(NotesHTML.squeezed("• 甲\n- 乙 B") == NotesHTML.squeezed("甲乙b"))
  #expect(NotesTools.contains("标题\n• 牛奶\n• 鸡蛋", html: NotesHTML.fromMarkdown("- 牛奶\n- 鸡蛋")))
  #expect(!NotesTools.contains("标题\n牛奶", html: NotesHTML.fromMarkdown("- 牛奶\n- 鸡蛋")))
  #expect(NotesTools.dropTitleLine("标题\n第一行\n\u{FFFC}", "标题") == "第一行\n[attachment]")
  #expect(NotesTools.attachmentType(name: "a.PDF", url: nil) == "application/pdf")
  #expect(NotesTools.attachmentType(name: "x", url: "https://e.com") == "url")
}

// MARK: - JXA Envelope

/// Evaluates a script in JavaScriptCore (stubbing Application and Path) and returns its completion value.
func evalJS(_ source: String) -> (value: String?, error: String?) {
  let ctx = JSContext()!
  var err: String?
  ctx.exceptionHandler = { _, e in err = e?.toString() }
  ctx.evaluateScript("var Application = function () { return {}; }; var Path = function (p) { return p; };")
  let v = ctx.evaluateScript(source)
  return (v?.isString == true ? v?.toString() : nil, err)
}

@Test func envelopeEmbedsParamsSafely() throws {
  let tricky = "引号\" 单引号' 反斜杠\\ 换行\n</script> \u{2028}\u{2029} ${x} ` 😀 \u{0}"
  let src = JXAEnvelope.source(prelude: "", body: "return { echo: P.s, n: P.n, arr: P.arr };", params: ["s": .string(tricky), "n": 1.5, "arr": ["a", nil]])
  let r = evalJS(src)
  #expect(r.error == nil)
  let out = try JXAEnvelope.decode(try JSON.parse(#require(r.value)))
  #expect(out["echo"]?.stringValue == tricky)
  #expect(out["n"]?.doubleValue == 1.5)
  #expect(out["arr"] == ["a", nil])
}

@Test func envelopeErrors() throws {
  let locked = evalJS(JXAEnvelope.source(prelude: "", body: "fail('LOCKED', '加锁了');", params: [:]))
  #expect(throws: ToolError.self) { try JXAEnvelope.decode(try JSON.parse(locked.value ?? "")) }
  do {
    _ = try JXAEnvelope.decode(try JSON.parse(locked.value ?? ""))
  } catch let e as ToolError {
    #expect(e.code == .locked)
    #expect(e.message == "加锁了")
  }
  func code(_ json: JSON) -> ErrorCode? {
    do { _ = try JXAEnvelope.decode(json) } catch let e as ToolError { return e.code } catch {}
    return nil
  }
  #expect(code(["ok": false, "error": ["code": "SCRIPT", "message": "x", "number": -1743]]) == .permissionDenied)
  #expect(code(["ok": false, "error": ["code": "SCRIPT", "message": "x", "number": -1728]]) == .notFound)
  #expect(code(["ok": false, "error": ["code": "SCRIPT", "message": "x", "number": 0]]) == .appError)
  #expect(code(["ok": false, "error": ["code": "CONFLICT", "message": "x"]]) == .conflict)
  #expect(code(["weird": true]) == .appError)
  #expect(try JXAEnvelope.decode(["ok": true]) == .null)
  // Plain JS Error carrying an errorNumber
  let thrown = evalJS(JXAEnvelope.source(prelude: "", body: "const e = new Error('no'); e.errorNumber = -1728; throw e;", params: [:]))
  #expect(code(try JSON.parse(thrown.value ?? "")) == .notFound)
}

/// All generated scripts parse as valid JavaScript (syntax check only, not executed).
@Test func allScriptsParse() {
  let notes = [
    NotesScripts.folders, NotesScripts.search, NotesScripts.snippets, NotesScripts.info, NotesScripts.get,
    NotesScripts.create, NotesScripts.setBody, NotesScripts.body, NotesScripts.updateMetadata,
    NotesScripts.folderCreate, NotesScripts.attachment, NotesScripts.attachmentSave, NotesScripts.delete,
  ]
  for b in notes {
    let src = JXAEnvelope.source(prelude: NotesScripts.prelude, body: b, params: ["x": 1])
    let r = evalJS("(function () { new Function(\(Scripting.jsLiteral(src))); return 'ok'; })()")
    #expect(r.error == nil, "\(r.error ?? "")\n\(b.prefix(80))")
  }
}

@Test func notesSnippetAndTagHelpers() throws {
  let body = """
    return {
      a: snippet(P.text, '标题', null),
      b: snippet(P.long, '标题', 'needle'),
      c: hasTag(P.text, '工作'), d: hasTag(P.text, '#工作'), e: hasTag(P.text, '工'), f: hasTag(P.text, 'a.b'),
      g: isDeletedFolder('最近删除'), h: isDeletedFolder('Notes')
    };
    """
  let long = "标题\n" + String(repeating: "x", count: 200) + " needle " + String(repeating: "y", count: 200)
  let r = evalJS(
    JXAEnvelope.source(
      prelude: NotesScripts.prelude, body: body, params: ["text": "标题\n今天 #工作\n\u{FFFC}  第二行", "long": .string(long)]))
  #expect(r.error == nil)
  let o = try JXAEnvelope.decode(try JSON.parse(#require(r.value)))
  #expect(o["a"]?.stringValue == "今天 #工作 第二行")
  let b = o["b"]?.stringValue ?? ""
  #expect(b.hasPrefix("…") && b.contains("needle") && b.hasSuffix("…"))
  #expect(o["c"] == true && o["d"] == true && o["e"] == false && o["f"] == false)
  #expect(o["g"] == true && o["h"] == false)
}

// MARK: - Tool Definitions

@Test func notesToolsRegister() throws {
  let tools = NotesTools.all
  #expect(tools.map(\.name) == ["notes_read", "notes_write", "notes_delete"])
  let registry = ToolRegistry(tools: tools)
  var cfg = Config()
  cfg.tools = ["all"]
  let write = try #require(registry.tool(named: "notes_write"))
  // Hide unverified attachment_export when experimental is off
  #expect(!registry.isVisible(write, try #require(write.action(named: "attachment_export")), config: cfg))
  cfg.experimental = true
  #expect(registry.isVisible(write, try #require(write.action(named: "attachment_export")), config: cfg))

  #expect(throws: ToolError.self) { _ = try registry.validate(write, ["action": "create", "title": "t"], config: cfg) }
  #expect(throws: ToolError.self) {
    _ = try registry.validate(write, ["action": "create", "title": "t", "body": "b", "if_version": "1"], config: cfg)
  }
}
