import Contacts
import CryptoKit
import Foundation
import MacMCPCore

/// Conversions between contact fields and Contacts.framework. Does not access the Contacts database so unit tests can use it directly.
enum ContactsModel {
  // MARK: - Fields

  /// Writable fields.
  static let writableFields = [
    "given_name", "family_name", "middle_name", "nickname", "organization", "department", "job_title",
    "emails", "phones", "addresses", "urls", "birthday", "note",
  ]

  /// Read-only fields.
  static let readOnlyFields = ["id", "name", "kind", "has_image", "version"]

  /// Default fields returned by get when fields is omitted: all except note.
  static let defaultGetFields = writableFields.filter { $0 != "note" } + readOnlyFields

  struct StringField {
    let field: String
    let key: String
    let get: KeyPath<CNContact, String>
    let set: ReferenceWritableKeyPath<CNMutableContact, String>
  }

  static let stringKeys: [StringField] = [
    .init(field: "given_name", key: CNContactGivenNameKey, get: \.givenName, set: \.givenName),
    .init(field: "family_name", key: CNContactFamilyNameKey, get: \.familyName, set: \.familyName),
    .init(field: "middle_name", key: CNContactMiddleNameKey, get: \.middleName, set: \.middleName),
    .init(field: "nickname", key: CNContactNicknameKey, get: \.nickname, set: \.nickname),
    .init(field: "organization", key: CNContactOrganizationNameKey, get: \.organizationName, set: \.organizationName),
    .init(field: "department", key: CNContactDepartmentNameKey, get: \.departmentName, set: \.departmentName),
    .init(field: "job_title", key: CNContactJobTitleKey, get: \.jobTitle, set: \.jobTitle),
  ]

  static let nameDescriptor = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)

  /// Contacts framework keys corresponding to a field.
  static func keys(for field: String) -> [CNKeyDescriptor] {
    if let s = stringKeys.first(where: { $0.field == field }) { return [s.key as CNKeyDescriptor] }
    switch field {
    case "emails": return [CNContactEmailAddressesKey as CNKeyDescriptor]
    case "phones": return [CNContactPhoneNumbersKey as CNKeyDescriptor]
    case "addresses": return [CNContactPostalAddressesKey as CNKeyDescriptor]
    case "urls": return [CNContactUrlAddressesKey as CNKeyDescriptor]
    case "birthday": return [CNContactBirthdayKey as CNKeyDescriptor]
    case "note": return [CNContactNoteKey as CNKeyDescriptor]
    case "name": return [nameDescriptor, CNContactOrganizationNameKey as CNKeyDescriptor]
    case "kind": return [CNContactTypeKey as CNKeyDescriptor]
    case "has_image": return [CNContactImageDataAvailableKey as CNKeyDescriptor]
    case "version": return writableFields.filter { $0 != "note" }.flatMap { keys(for: $0) }
    default: return []
    }
  }

  /// Contacts keys required for a list of fields. Always includes name keys for sorting, display, and confirmation prompts.
  static func keys(for fields: [String]) -> [CNKeyDescriptor] {
    var out: [CNKeyDescriptor] = [nameDescriptor, CNContactOrganizationNameKey as CNKeyDescriptor]
    for f in fields { out += keys(for: f) }
    return out
  }

  static let allFields = writableFields + readOnlyFields

  /// Validate the fields parameter.
  static func checkFields(_ fields: [String]) throws {
    let bad = fields.filter { !allFields.contains($0) }
    if !bad.isEmpty {
      throw ToolError.invalid("Unknown fields: \(bad.joined(separator: ", "))", details: ["allowed": .array(allFields.map { .string($0) })])
    }
  }

  // MARK: - Labels

  /// System labels <-> external names. Custom labels pass through as-is.
  static let labelNames: [(label: String, name: String)] = [
    (CNLabelHome, "home"),
    (CNLabelWork, "work"),
    (CNLabelOther, "other"),
    (CNLabelSchool, "school"),
    (CNLabelEmailiCloud, "icloud"),
    (CNLabelURLAddressHomePage, "homepage"),
    (CNLabelPhoneNumberMobile, "mobile"),
    (CNLabelPhoneNumberiPhone, "iphone"),
    (CNLabelPhoneNumberAppleWatch, "apple_watch"),
    (CNLabelPhoneNumberMain, "main"),
    (CNLabelPhoneNumberHomeFax, "home_fax"),
    (CNLabelPhoneNumberWorkFax, "work_fax"),
    (CNLabelPhoneNumberOtherFax, "other_fax"),
    (CNLabelPhoneNumberPager, "pager"),
  ]

  static func labelName(_ label: String?) -> String? {
    guard let label, !label.isEmpty else { return nil }
    if let m = labelNames.first(where: { $0.label == label }) { return m.name }
    // Other system labels have the form _$!<Anniversary>!$_
    if label.hasPrefix("_$!<"), label.hasSuffix(">!$_") {
      return String(label.dropFirst(4).dropLast(4)).lowercased()
    }
    return label
  }

  static func systemLabel(_ name: String?) -> String? {
    guard let name, !name.isEmpty else { return nil }
    if let m = labelNames.first(where: { $0.name == name.lowercased() }) { return m.label }
    return name
  }

  // MARK: - Birthday

  /// "YYYY-MM-DD", or "--MM-DD" when year is absent (vCard format).
  static func formatBirthday(_ c: DateComponents) -> String? {
    guard let m = c.month, let d = c.day else { return nil }
    if let y = c.year, y != NSDateComponentUndefined { return String(format: "%04d-%02d-%02d", y, m, d) }
    return String(format: "--%02d-%02d", m, d)
  }

  static func parseBirthday(_ s: String) throws -> DateComponents {
    let t = s.trimmingCharacters(in: .whitespaces)
    var c = DateComponents()
    c.calendar = Calendar(identifier: .gregorian)
    if let m = t.wholeMatch(of: #/^(\d{4})-(\d{2})-(\d{2})$/#) {
      c.year = Int(m.1); c.month = Int(m.2); c.day = Int(m.3)
    } else if let m = t.wholeMatch(of: #/^(?:--)?(\d{2})-(\d{2})$/#) {
      c.month = Int(m.1); c.day = Int(m.2)
    } else {
      throw ToolError.invalid("birthday must be YYYY-MM-DD, or --MM-DD without a year: \(s)")
    }
    let maxDay = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard let mo = c.month, (1...12).contains(mo), let d = c.day, d >= 1, d <= maxDay[mo - 1] else {
      throw ToolError.invalid("Invalid birthday date: \(s)")
    }
    if c.year != nil {
      var cal = Calendar(identifier: .gregorian)
      cal.timeZone = TimeZone(secondsFromGMT: 0)!
      guard let date = cal.date(from: c), cal.component(.day, from: date) == d else {
        throw ToolError.invalid("Invalid birthday date: \(s)")
      }
    }
    return c
  }

  // MARK: - Array fields

  static func labeled(_ json: JSON, field: String) throws -> (label: String?, value: String) {
    guard let o = json.objectValue else { throw ToolError.invalid("Each item in \(field) must be a {label, value} object") }
    let extra = o.keys.filter { $0 != "label" && $0 != "value" }
    if !extra.isEmpty { throw ToolError.invalid("Unexpected keys in \(field) item: \(extra.sorted().joined(separator: ", "))") }
    let label: String?
    switch o["label"] {
    case nil, .null?: label = nil
    case .string(let s)?: label = s.isEmpty ? nil : s
    default: throw ToolError.invalid("\(field).label must be a string")
    }
    guard let v = o["value"]?.stringValue?.trimmingCharacters(in: .whitespaces), !v.isEmpty else {
      throw ToolError.invalid("\(field).value must be a non-empty string")
    }
    return (label, v)
  }

  static let addressKeys = ["label", "street", "city", "state", "postal_code", "country", "iso_country_code", "sub_locality"]

  static func address(_ json: JSON) throws -> (label: String?, value: CNPostalAddress) {
    guard let o = json.objectValue else { throw ToolError.invalid("Each item in addresses must be an object") }
    let extra = o.keys.filter { !addressKeys.contains($0) }
    if !extra.isEmpty { throw ToolError.invalid("Unexpected keys in addresses item: \(extra.sorted().joined(separator: ", "))") }
    func str(_ k: String) throws -> String {
      switch o[k] {
      case nil, .null?: return ""
      case .string(let s)?: return s
      default: throw ToolError.invalid("addresses.\(k) must be a string")
      }
    }
    let a = CNMutablePostalAddress()
    a.street = try str("street")
    a.city = try str("city")
    a.state = try str("state")
    a.postalCode = try str("postal_code")
    a.country = try str("country")
    a.isoCountryCode = try str("iso_country_code").lowercased()
    a.subLocality = try str("sub_locality")
    if [a.street, a.city, a.state, a.postalCode, a.country, a.subLocality].allSatisfy({ $0.isEmpty }) {
      throw ToolError.invalid("Each item in addresses must include at least one address field")
    }
    let label = try str("label")
    return (label.isEmpty ? nil : label, a.copy() as! CNPostalAddress)
  }

  static func addressJSON(_ lv: CNLabeledValue<CNPostalAddress>) -> JSON {
    let a = lv.value
    func s(_ v: String) -> String? { v.isEmpty ? nil : v }
    return JSON.obj([
      "label": labelName(lv.label),
      "street": s(a.street), "sub_locality": s(a.subLocality), "city": s(a.city), "state": s(a.state),
      "postal_code": s(a.postalCode), "country": s(a.country), "iso_country_code": s(a.isoCountryCode),
    ])
  }

  // MARK: - Writes

  /// Replaces array fields as a whole while reusing existing CNLabeledValue entries for unchanged values
  /// (preserving their identifiers and updating only labels) so saves contain only real additions/removals and reduce sync conflicts.
  static func merge<T>(
    _ existing: [CNLabeledValue<T>], _ wanted: [(label: String?, value: T)], same: (T, T) -> Bool
  ) -> [CNLabeledValue<T>] {
    var pool = existing
    return wanted.map { w in
      if let i = pool.firstIndex(where: { same($0.value, w.value) }) {
        let old = pool.remove(at: i)
        return old.label == w.label ? old : old.settingLabel(w.label)
      }
      return CNLabeledValue(label: w.label, value: w.value)
    }
  }

  static func sameAddress(_ a: CNPostalAddress, _ b: CNPostalAddress) -> Bool {
    [a.street, a.subLocality, a.city, a.state, a.postalCode, a.country, a.isoCountryCode]
      == [b.street, b.subLocality, b.city, b.state, b.postalCode, b.country, b.isoCountryCode]
  }

  /// Return existing labeled values if the key was fetched, or empty for newly created contacts.
  static func existing<T>(_ c: CNMutableContact, _ key: String, _ get: (CNMutableContact) -> [CNLabeledValue<T>]) -> [CNLabeledValue<T>] {
    c.isKeyAvailable(key) ? get(c) : []
  }

  /// Callers must check note availability beforehand; this helper only assigns values.
  static func apply(_ args: Args, to c: CNMutableContact) throws -> [String] {
    var applied: [String] = []
    for s in stringKeys where args.isPresent(s.field) {
      c[keyPath: s.set] = try args.string(s.field) ?? ""
      applied.append(s.field)
    }
    if args.isPresent("emails") {
      let wanted = try (args.array("emails") ?? []).map {
        let (l, v) = try labeled($0, field: "emails")
        return (label: systemLabel(l), value: v as NSString)
      }
      c.emailAddresses = merge(existing(c, CNContactEmailAddressesKey) { $0.emailAddresses }, wanted) { $0 == $1 }
      applied.append("emails")
    }
    if args.isPresent("phones") {
      let wanted = try (args.array("phones") ?? []).map {
        let (l, v) = try labeled($0, field: "phones")
        return (label: systemLabel(l), value: CNPhoneNumber(stringValue: v))
      }
      c.phoneNumbers = merge(existing(c, CNContactPhoneNumbersKey) { $0.phoneNumbers }, wanted) {
        $0.stringValue == $1.stringValue
      }
      applied.append("phones")
    }
    if args.isPresent("urls") {
      let wanted = try (args.array("urls") ?? []).map {
        let (l, v) = try labeled($0, field: "urls")
        return (label: systemLabel(l), value: v as NSString)
      }
      c.urlAddresses = merge(existing(c, CNContactUrlAddressesKey) { $0.urlAddresses }, wanted) { $0 == $1 }
      applied.append("urls")
    }
    if args.isPresent("addresses") {
      let wanted = try (args.array("addresses") ?? []).map {
        let (l, v) = try address($0)
        return (label: systemLabel(l), value: v)
      }
      c.postalAddresses = merge(existing(c, CNContactPostalAddressesKey) { $0.postalAddresses }, wanted, same: sameAddress)
      applied.append("addresses")
    }
    if args.isPresent("birthday") {
      c.birthday = try args.string("birthday").map(parseBirthday)
      applied.append("birthday")
    }
    if args.isPresent("note") {
      c.note = try args.string("note") ?? ""
      applied.append("note")
    }
    return applied
  }

  // MARK: - Output

  static let unnamed = "(Unnamed)"

  static func displayName(_ c: CNContact) -> String {
    if c.areKeysAvailable([nameDescriptor]), let n = CNContactFormatter.string(from: c, style: .fullName), !n.isEmpty {
      return n
    }
    if c.isKeyAvailable(CNContactOrganizationNameKey), !c.organizationName.isEmpty { return c.organizationName }
    return unnamed
  }

  /// Full contact JSON containing only fetched fields. When `fields` is provided, keeps only those fields and id.
  static func json(_ c: CNContact, id: String, fields: [String]? = nil) -> JSON {
    var o: [String: JSON] = ["id": .string(id)]
    func avail(_ k: String) -> Bool { c.isKeyAvailable(k) }
    o["name"] = .string(displayName(c))
    for s in stringKeys where avail(s.key) {
      let v = c[keyPath: s.get]
      if !v.isEmpty { o[s.field] = .string(v) }
    }
    if avail(CNContactTypeKey) { o["kind"] = .string(c.contactType == .organization ? "organization" : "person") }
    if avail(CNContactImageDataAvailableKey) { o["has_image"] = .bool(c.imageDataAvailable) }
    if avail(CNContactEmailAddressesKey) {
      o["emails"] = .array(c.emailAddresses.map { JSON.obj(["label": labelName($0.label), "value": $0.value as String]) })
    }
    if avail(CNContactPhoneNumbersKey) {
      o["phones"] = .array(c.phoneNumbers.map { JSON.obj(["label": labelName($0.label), "value": $0.value.stringValue]) })
    }
    if avail(CNContactUrlAddressesKey) {
      o["urls"] = .array(c.urlAddresses.map { JSON.obj(["label": labelName($0.label), "value": $0.value as String]) })
    }
    if avail(CNContactPostalAddressesKey) { o["addresses"] = .array(c.postalAddresses.map(addressJSON)) }
    if avail(CNContactBirthdayKey), let b = c.birthday, let s = formatBirthday(b) { o["birthday"] = .string(s) }
    if avail(CNContactNoteKey), !c.note.isEmpty { o["note"] = .string(c.note) }
    if let v = version(c) { o["version"] = .string(v) }
    if let fields { o = o.filter { $0.key == "id" || fields.contains($0.key) } }
    return .object(o)
  }

  /// Post-write verification view: includes only specified fields and compares phone numbers by digits since macOS may reformat them on save.
  static func comparable(_ c: CNContact, fields: [String]) -> JSON {
    guard case .object(var o) = json(c, id: "", fields: fields) else { return .null }
    o.removeValue(forKey: "id")
    if case .array(let phones)? = o["phones"] {
      o["phones"] = .array(phones.map { $0.merging(["value": $0["value"]?.stringValue.map { .string(digits($0)) }]) })
    }
    return .object(o)
  }

  /// Brief search result representation: name, organization, and first email and phone.
  static func brief(_ c: CNContact, id: String) -> JSON {
    JSON.obj([
      "id": id,
      "name": displayName(c),
      "organization": c.isKeyAvailable(CNContactOrganizationNameKey) && !c.organizationName.isEmpty ? c.organizationName : nil,
      "email": c.isKeyAvailable(CNContactEmailAddressesKey) ? c.emailAddresses.first.map { $0.value as String } : nil,
      "phone": c.isKeyAvailable(CNContactPhoneNumbersKey) ? c.phoneNumbers.first?.value.stringValue : nil,
    ])
  }

  /// Version hash of all writable fields except note. Contacts exposes no modification timestamp, so a content digest is used instead; requires all relevant keys to be fetched.
  static func version(_ c: CNContact) -> String? {
    let ks = keys(for: "version")
    guard c.areKeysAvailable(ks) else { return nil }
    var parts: [String] = []
    for s in stringKeys { parts.append("\(s.field)=\(c[keyPath: s.get])") }
    func lv(_ name: String, _ items: [(String?, String)]) {
      parts.append(name + "=" + items.map { "\($0.0 ?? "")\u{1F}\($0.1)" }.joined(separator: "\u{1E}"))
    }
    lv("emails", c.emailAddresses.map { ($0.label, $0.value as String) })
    lv("phones", c.phoneNumbers.map { ($0.label, $0.value.stringValue) })
    lv("urls", c.urlAddresses.map { ($0.label, $0.value as String) })
    lv(
      "addresses",
      c.postalAddresses.map { a in
        let v = a.value
        return (a.label, [v.street, v.subLocality, v.city, v.state, v.postalCode, v.country, v.isoCountryCode].joined(separator: "\u{1D}"))
      })
    parts.append("birthday=\(c.birthday.flatMap(formatBirthday) ?? "")")
    let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
    return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  // MARK: - Search

  static func digits(_ s: String) -> String { s.filter(\.isNumber) }

  /// Check whether a query looks like a phone number: all digits after stripping +, -, spaces, dots, and parentheses, with at least 3 digits.
  static func phoneQuery(_ q: String) -> String? {
    let stripped = q.filter { !" +-()（）.".contains($0) }
    guard stripped.count >= 3, stripped.allSatisfy(\.isNumber) else { return nil }
    return stripped
  }

  /// Case-insensitive substring match across name, nickname, organization, department, emails, and phone numbers (matched by digits).
  static func matches(_ c: CNContact, query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    if q.isEmpty { return true }
    var texts = [displayName(c)]
    for s in stringKeys where c.isKeyAvailable(s.key) {
      texts.append(c[keyPath: s.get])
    }
    if c.isKeyAvailable(CNContactFamilyNameKey), c.isKeyAvailable(CNContactGivenNameKey) {
      texts.append(c.familyName + c.givenName)
      texts.append(c.givenName + " " + c.familyName)
    }
    if c.isKeyAvailable(CNContactEmailAddressesKey) { texts += c.emailAddresses.map { $0.value as String } }
    if texts.contains(where: { $0.lowercased().contains(q) }) { return true }
    if let pq = phoneQuery(q), c.isKeyAvailable(CNContactPhoneNumbersKey) {
      return c.phoneNumbers.contains { digits($0.value.stringValue).contains(pq) }
    }
    return false
  }

  /// Keys fetched during contact search.
  static let searchKeys: [CNKeyDescriptor] =
    keys(for: ["given_name", "family_name", "middle_name", "nickname", "organization", "department", "job_title", "emails", "phones"])
}
