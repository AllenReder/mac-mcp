import Contacts
import Foundation
import Photos
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

// Pure logic tests only: never touches Contacts or Photos databases or triggers permission prompts.

// MARK: - Contacts

@Test func contactLabelsRoundTrip() {
  #expect(ContactsModel.labelName(CNLabelHome) == "home")
  #expect(ContactsModel.labelName(CNLabelPhoneNumberMobile) == "mobile")
  #expect(ContactsModel.labelName("_$!<Anniversary>!$_") == "anniversary")
  #expect(ContactsModel.labelName("微信") == "微信")
  #expect(ContactsModel.labelName(nil) == nil)
  #expect(ContactsModel.systemLabel("work") == CNLabelWork)
  #expect(ContactsModel.systemLabel("iPhone") == CNLabelPhoneNumberiPhone)
  #expect(ContactsModel.systemLabel("微信") == "微信")
  for (label, name) in ContactsModel.labelNames {
    #expect(ContactsModel.systemLabel(ContactsModel.labelName(label)) == label, "\(name)")
  }
}

@Test func contactBirthday() throws {
  let full = try ContactsModel.parseBirthday("1990-05-17")
  #expect(full.year == 1990 && full.month == 5 && full.day == 17)
  #expect(ContactsModel.formatBirthday(full) == "1990-05-17")
  let noYear = try ContactsModel.parseBirthday("--02-29")
  #expect(noYear.year == nil)
  #expect(ContactsModel.formatBirthday(noYear) == "--02-29")
  #expect(try ContactsModel.parseBirthday("05-17").month == 5)
  #expect(throws: ToolError.self) { try ContactsModel.parseBirthday("2026-02-29") }
  #expect(throws: ToolError.self) { try ContactsModel.parseBirthday("--13-01") }
  #expect(throws: ToolError.self) { try ContactsModel.parseBirthday("1990/05/17") }
}

@Test func contactApplyAndJSON() throws {
  let c = CNMutableContact()
  let applied = try ContactsModel.apply(
    Args([
      "family_name": "张", "given_name": "三", "organization": "示例公司",
      "emails": [["label": "work", "value": "zhang@example.com"], ["value": "z3@example.com"]],
      "phones": [["label": "mobile", "value": "138 0013 8000"]],
      "addresses": [["label": "home", "city": "上海", "sub_locality": "徐汇区", "street": "某路 1 号"]],
      "urls": [["label": "homepage", "value": "https://example.com"]],
      "birthday": "--05-17",
    ]), to: c)
  #expect(
    Set(applied) == ["family_name", "given_name", "organization", "emails", "phones", "addresses", "urls", "birthday"])
  #expect(c.emailAddresses.first?.label == CNLabelWork)
  #expect(c.emailAddresses.last?.label == nil)
  let j = ContactsModel.json(c, id: "contact:x")
  #expect(j["family_name"] == "张")
  #expect(j["emails"]?.arrayValue?.count == 2)
  #expect(j["emails"]?.arrayValue?.first?["label"] == "work")
  #expect(j["phones"]?.arrayValue?.first?["value"] == "138 0013 8000")
  #expect(j["addresses"]?.arrayValue?.first?["sub_locality"] == "徐汇区")
  #expect(j["birthday"] == "--05-17")
  #expect(j["version"]?.stringValue?.count == 16)
  #expect(j["note"] == nil)

  // Replace entire array; clear with null
  let applied2 = try ContactsModel.apply(Args(["emails": [], "organization": .null, "birthday": .null]), to: c)
  #expect(Set(applied2) == ["emails", "organization", "birthday"])
  #expect(c.emailAddresses.isEmpty && c.organizationName.isEmpty && c.birthday == nil)

  // Field projection
  let p = ContactsModel.json(c, id: "contact:x", fields: ["phones"])
  #expect(Set(p.objectValue?.keys.map { $0 } ?? []) == ["id", "phones"])
}

@Test func contactApplyRejectsBadInput() {
  let c = CNMutableContact()
  #expect(throws: ToolError.self) { try ContactsModel.apply(Args(["emails": [["label": "work"]]]), to: c) }
  #expect(throws: ToolError.self) { try ContactsModel.apply(Args(["emails": ["a@example.com"]]), to: c) }
  #expect(throws: ToolError.self) { try ContactsModel.apply(Args(["phones": [["value": "1", "type": "x"]]]), to: c) }
  #expect(throws: ToolError.self) { try ContactsModel.apply(Args(["addresses": [["label": "home"]]]), to: c) }
  #expect(throws: ToolError.self) { try ContactsModel.apply(Args(["addresses": [["zip": "200000"]]]), to: c) }
  #expect(throws: ToolError.self) { try ContactsModel.apply(Args(["birthday": "明天"]), to: c) }
}

@Test func contactArrayReplaceKeepsIdentifiers() throws {
  let c = CNMutableContact()
  _ = try ContactsModel.apply(Args(["emails": [["label": "home", "value": "a@x.com"], ["value": "b@x.com"]]]), to: c)
  let idA = c.emailAddresses[0].identifier
  let idB = c.emailAddresses[1].identifier
  // Full replacement: relabel and move a to end, delete b, add c
  _ = try ContactsModel.apply(Args(["emails": [["value": "c@x.com"], ["label": "work", "value": "a@x.com"]]]), to: c)
  #expect(c.emailAddresses.map { $0.value as String } == ["c@x.com", "a@x.com"])
  #expect(c.emailAddresses[1].identifier == idA)
  #expect(c.emailAddresses[1].label == CNLabelWork)
  #expect(!c.emailAddresses.map(\.identifier).contains(idB))
}

@Test func contactVersion() throws {
  let c = CNMutableContact()
  _ = try ContactsModel.apply(Args(["given_name": "Ann", "phones": [["value": "123"]]]), to: c)
  let v1 = try #require(ContactsModel.version(c))
  c.note = "备注不影响 version"
  #expect(ContactsModel.version(c) == v1)
  _ = try ContactsModel.apply(Args(["phones": [["label": "work", "value": "123"]]]), to: c)
  #expect(ContactsModel.version(c) != v1)
}

@Test func contactSearchMatching() throws {
  let c = CNMutableContact()
  _ = try ContactsModel.apply(
    Args([
      "family_name": "王", "given_name": "小明", "nickname": "Ming", "organization": "Acme",
      "emails": [["value": "Ming.Wang@Example.com"]], "phones": [["value": "+86 138-0013-8000"]],
    ]), to: c)
  #expect(ContactsModel.matches(c, query: "王小明"))
  #expect(ContactsModel.matches(c, query: "ming"))
  #expect(ContactsModel.matches(c, query: "acme"))
  #expect(ContactsModel.matches(c, query: "example.com"))
  #expect(ContactsModel.matches(c, query: "1380013"))
  #expect(ContactsModel.matches(c, query: "138 0013 8000"))
  #expect(!ContactsModel.matches(c, query: "李"))
  #expect(!ContactsModel.matches(c, query: "999"))
  #expect(ContactsModel.phoneQuery("12") == nil)
  #expect(ContactsModel.phoneQuery("(021) 555") == "021555")
}

@Test func contactFieldsCheck() {
  #expect(throws: Never.self) { try ContactsModel.checkFields(["name", "emails", "note", "version"]) }
  #expect(throws: ToolError.self) { try ContactsModel.checkFields(["email"]) }
  #expect(!ContactsModel.defaultGetFields.contains("note"))
}

// MARK: - Argument Validation (via Registry, without invoking handlers)

func validateCP(_ tool: String, _ args: [String: JSON]) throws -> (ActionSpec, Args) {
  let registry = ToolRegistry(tools: AllTools.make())
  var cfg = Config()
  cfg.tools = ["all"]
  cfg.experimental = true
  let spec = try #require(registry.tool(named: tool))
  return try registry.validate(spec, args, config: cfg)
}

@Test func contactsAndPhotosValidation() throws {
  #expect(try validateCP("contacts_write", ["action": "create", "organization": "Acme"]).0.name == "create")
  #expect(throws: ToolError.self) { try validateCP("contacts_write", ["action": "create", "note": "x"]) }
  #expect(throws: ToolError.self) { try validateCP("contacts_write", ["action": "group_members", "group_id": "cgroup:1"]) }
  #expect(throws: ToolError.self) { try validateCP("contacts_read", ["action": "groups", "query": "x"]) }
  #expect(try validateCP("contacts_delete", ["ids": ["contact:1"]]).0.name == "")
  #expect(throws: ToolError.self) { try validateCP("photos_write", ["action": "update", "ids": ["asset:1"]]) }
  #expect(throws: ToolError.self) { try validateCP("photos_write", ["action": "delete", "ids": ["asset:1"]]) }
  #expect(throws: ToolError.self) { try validateCP("photos_read", ["action": "preview", "id": "asset:1", "query": "x"]) }
  #expect(throws: ToolError.self) { try validateCP("photos_read", ["action": "search", "subtypes": ["selfie"]]) }
  #expect(try validateCP("photos_read", ["action": "search", "subtypes": ["screenshot", "live"]]).0.name == "search")
}

// MARK: - Photos

@Test func photoSubtypes() throws {
  let m = try PhotosModel.subtypeMask(["screenshot", "live"])
  #expect(m.contains(.photoScreenshot) && m.contains(.photoLive))
  #expect(PhotosModel.subtypes(m) == ["screenshot", "live"])
  #expect(throws: ToolError.self) { try PhotosModel.subtypeMask(["selfie"]) }
  #expect(PhotosModel.mediaType("photo") == .image)
  #expect(PhotosModel.mediaTypeName(.video) == "video")
}

@Test func photoExportSelection() {
  typealias R = PhotosModel.Resource
  let live = [
    R(type: .photo, filename: "IMG_0001.HEIC"), R(type: .pairedVideo, filename: "IMG_0001.MOV"),
    R(type: .adjustmentData, filename: "Adjustments.plist"),
  ]
  #expect(PhotosModel.select(live, version: "current").map(\.type) == [.photo, .pairedVideo])
  #expect(PhotosModel.select(live, version: "original").map(\.type) == [.photo, .pairedVideo])

  let edited = [
    R(type: .photo, filename: "IMG_0002.HEIC"), R(type: .fullSizePhoto, filename: "FullSizeRender.jpeg"),
    R(type: .adjustmentData, filename: "Adjustments.plist"), R(type: .alternatePhoto, filename: "IMG_0002.DNG"),
  ]
  #expect(PhotosModel.select(edited, version: "current").map(\.type) == [.fullSizePhoto])
  #expect(PhotosModel.select(edited, version: "original").map(\.type) == [.photo, .alternatePhoto])

  var used = Set<String>()
  let rendered = PhotosModel.select(edited, version: "current")[0]
  #expect(PhotosModel.exportName(for: rendered, all: edited, used: &used) == "IMG_0002.jpeg")
  // Duplicate filename within the same export
  #expect(PhotosModel.exportName(for: rendered, all: edited, used: &used) == "IMG_0002 (2).jpeg")
  #expect(PhotosModel.exportName(for: live[1], all: live, used: &used) == "IMG_0001.MOV")
  #expect(PhotosModel.exportName(for: live[0], all: live, used: &used) == "IMG_0001.HEIC")
}

@Test func photoPreviewFit() {
  #expect(PhotosModel.fit(width: 4032, height: 3024, maxPixels: 1024) == (1024, 768, true))
  #expect(PhotosModel.fit(width: 3024, height: 4032, maxPixels: 1024) == (768, 1024, true))
  #expect(PhotosModel.fit(width: 800, height: 600, maxPixels: 1024) == (800, 600, false))
}

@Test func photoExifDropsBinary() {
  let props: [String: Any] = [
    kCGImagePropertyExifDictionary as String: ["FNumber": 1.8, "MakerNote": Data([1, 2])],
    kCGImagePropertyGPSDictionary as String: ["Latitude": 31.2],
    kCGImagePropertyPixelWidth as String: 4032,
  ]
  let j = PhotosModel.exif(props)
  #expect(j["exif"]?["FNumber"] == 1.8)
  #expect(j["exif"]?["MakerNote"] == nil)
  #expect(j["gps"]?["Latitude"] == 31.2)
  #expect(j["PixelWidth"] == 4032)
  #expect(j["tiff"] == nil)
}
