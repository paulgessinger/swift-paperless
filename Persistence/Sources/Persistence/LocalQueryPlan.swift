import DataModel
import Foundation
import GRDB

/// Why a filter can't be evaluated over the cached documents.
public enum LocalQueryUnsupportedReason: String, Hashable, Sendable, CaseIterable {
  /// A search over texts while not every document's text is stored and
  /// indexed.
  case textSearch
  /// A search over texts with a term of one character, or any search with a
  /// term of one or two where the caller asked to leave those out. A short
  /// term is part of so many of the index's terms that looking them up is
  /// slow.
  case shortSearch
  /// A `query` in the server's search syntax, other than the relative date
  /// ranges the app writes itself.
  case advancedSearch
  /// A custom field condition on a field type or operator with no local
  /// equivalent.
  case customFields
  /// Any other rule, e.g. duplicates or "more like this".
  case otherRules
}

/// A document filter translated to SQL over the cached `document` rows.
///
/// Built from the ``FilterState``, one condition per active filter. The aim is
/// the server's answer for the same rows, not a guarantee of it: `added` and
/// `modified` days and relative date ranges are taken in `calendar`'s time
/// zone, name sorts ignore ASCII case, missing sort values go last when
/// ascending, and a text search has the meaning of the 3.x simple search on
/// every server. A search text the request carries in `query`, as a 3.x
/// server needs next to a relative date range, is matched there as whole
/// words and so has no translation.
///
/// One filter without a translation makes the whole query unsupported:
/// leaving it out would answer a different, wider question.
///
/// Every value reaches SQLite as a bound argument of a GRDB `SQL` literal;
/// the only raw SQL is the constant text in this file.
///
/// The titles are searched in SQL (`swp_term_match`, see
/// ``SimpleSearchAnalyzer/termMatch``). The texts are not: the caller looks
/// each needle of ``textSearch`` up in the text index and passes the
/// documents to ``addSearchConditions(contentMatches:)``.
struct LocalQueryPlan {
  private(set) var conditions: [SQL] = []
  /// Why the filter can't be evaluated. The conditions are only the filter's
  /// meaning while this is empty.
  private(set) var unsupported: Set<LocalQueryUnsupportedReason> = []
  var isSupported: Bool { unsupported.isEmpty }
  private(set) var textSearch: TextSearch?
  let order: SQL

  /// The filters the plan covers, for logs. Names only, no values.
  private(set) var filters: [String] = []

  /// A search for documents where each of `needles` is part of a term of the
  /// title or of the text, whichever of the two is searched.
  struct TextSearch: Equatable {
    let needles: [String]
    let inTitle: Bool
    let inContent: Bool

    var isShort: Bool { needles.contains { $0.count < 3 } }
  }

  private let serverID: UUID
  private let calendar: Calendar
  private let now: Date
  private let customFields: [UInt: CustomFieldDataType]
  private let selectOptions: [UInt: Set<String>]

  /// Gregorian like the stored days, with the device's time zone and first
  /// weekday.
  static var deviceCalendar: Calendar {
    var calendar = DocumentDay.calendar
    calendar.locale = .current
    return calendar
  }

  /// - Parameter selectOptions: The option ids of each select field.
  init(
    filter: FilterState, searchApi: FilterState.SearchApi, serverID: UUID,
    customFields: [UInt: CustomFieldDataType], selectOptions: [UInt: Set<String>] = [:],
    calendar: Calendar = LocalQueryPlan.deviceCalendar, now: Date = Date()
  ) {
    self.serverID = serverID
    self.calendar = calendar
    self.now = now
    self.customFields = customFields
    self.selectOptions = selectOptions
    order = Self.order(field: filter.sortField, descending: filter.sortOrder.reverse)

    add(filter.correspondent, column: Self.correspondent, name: "correspondent")
    add(filter.documentType, column: Self.documentType, name: "documentType")
    add(filter.storagePath, column: Self.storagePath, name: "storagePath")
    add(filter.owner, column: Self.owner, name: "owner")
    add(filter.tags)
    add(filter.asn)
    add(filter.date.created, column: Self.created, name: "created", isDay: true)
    add(filter.date.added, column: Self.added, name: "added")
    add(filter.date.modified, column: Self.modified, name: "modified")
    add(filter.customField)
    // Only parses the search into `textSearch`; its conditions need the text
    // index and come later, through `addSearchConditions(contentMatches:)`.
    // The request carries a search text either in a rule of its own, checked
    // for here, or folded into `query`, which has no translation.
    parseSearch(
      text: filter.searchText, mode: filter.searchMode,
      sentAsQuery: !filter.rules(for: searchApi).contains {
        [.title, .simpleTitle, .content, .titleContent, .simpleText].contains($0.ruleType)
      })

    if filter.duplicates != .any {
      recordFilter("duplicates", unsupported: .otherRules)
    }
    // Rules the filter state has no field for. A typed search supersedes
    // "more like this", as it does in the request.
    let passedThrough = filter.remaining.filter {
      filter.searchText.isEmpty || $0.ruleType != .fulltextMorelike
    }
    if !passedThrough.isEmpty {
      recordFilter("remaining", unsupported: .otherRules)
    }
  }

  /// Record that the filter called `name` is active, and with `reason` that
  /// it has no translation.
  private mutating func recordFilter(
    _ name: String, unsupported reason: LocalQueryUnsupportedReason? = nil
  ) {
    filters.append(name)
    if let reason { markUnsupported(reason) }
  }

  mutating func markUnsupported(_ reason: LocalQueryUnsupportedReason) {
    unsupported.insert(reason)
  }

  /// Add the conditions of ``textSearch``, one per needle: the needle is in
  /// the title (matched in SQL), or the document is one of those whose text
  /// has the needle.
  ///
  /// - Parameter documents: For each needle, in order, the ids of the
  ///   documents whose text has it, looked up in the text index by the
  ///   caller. `nil` if the texts are not searched.
  mutating func addSearchConditions(contentMatches documents: [Set<UInt>]?) {
    guard let search = textSearch else { return }
    for (index, needle) in search.needles.enumerated() {
      let bounded = search.needles.count > 1 && Database.isDecimal(needle)
      var either: [SQL] = []
      if search.inTitle {
        either.append("swp_term_match(d.title, \(needle), \(bounded))")
      }
      if search.inContent, let documents {
        // One bound argument however many ids: a list would run into SQLite's
        // limit on bound values. The string holds integers only, and SQLite
        // receives it as a text value that `json_each` parses, not as SQL.
        let ids = "[" + documents[index].sorted().map(String.init).joined(separator: ",") + "]"
        either.append("d.id IN (SELECT value FROM json_each(\(ids)))")
      }
      conditions.append("(\(either.joined(separator: " OR ")))")
    }
  }

  // MARK: - Columns

  private static let correspondent: SQL = "d.correspondent_id"
  private static let documentType: SQL = "d.document_type_id"
  private static let storagePath: SQL = "d.storage_path_id"
  private static let owner: SQL = "d.owner_id"
  private static let created: SQL = "d.created"
  private static let added: SQL = "d.added"
  private static let modified: SQL = "d.modified"

  // MARK: - Elements, tags, ASN

  private mutating func add(_ filter: FilterState.Filter, column: SQL, name: String) {
    switch filter {
    case .any:
      return
    case .notAssigned:
      conditions.append("\(column) IS NULL")
    case .anyOf(let ids):
      guard !ids.isEmpty else { return }
      conditions.append("\(column) IN \(ids)")
    case .noneOf(let ids):
      guard !ids.isEmpty else { return }
      // The server's `exclude()` keeps documents without a value.
      conditions.append("(\(column) IS NULL OR \(column) NOT IN \(ids))")
    }
    recordFilter(name)
  }

  private mutating func add(_ filter: FilterState.TagFilter) {
    // The documents with a tag, once, through `document_tag`'s index by tag.
    // The server is bound, not taken from `d`: a subquery that refers to the
    // outer row runs again for every document.
    func tagged(_ ids: [UInt]) -> SQL {
      """
      d.id IN (SELECT t.document_id FROM document_tag t \
      WHERE t.server_id = \(serverID) AND t.tag_id IN \(ids))
      """
    }
    switch filter {
    case .any:
      return
    case .notAssigned:
      conditions.append(
        """
        NOT EXISTS (SELECT 1 FROM document_tag t \
        WHERE t.server_id = d.server_id AND t.document_id = d.id)
        """)
    case .allOf(let include, let exclude):
      guard !include.isEmpty || !exclude.isEmpty else { return }
      conditions += include.map { tagged([$0]) }
      if !exclude.isEmpty {
        conditions.append("NOT \(tagged(exclude))")
      }
    case .anyOf(let ids):
      guard !ids.isEmpty else { return }
      conditions.append(tagged(ids))
    }
    recordFilter("tags")
  }

  private mutating func add(_ filter: FilterState.AsnFilter) {
    switch filter {
    case .any: return
    case .isNull: conditions.append("d.asn IS NULL")
    case .isNotNull: conditions.append("d.asn IS NOT NULL")
    case .equalTo(let value): conditions.append("d.asn = \(value)")
    case .lessThan(let value): conditions.append("d.asn < \(value)")
    case .greaterThan(let value): conditions.append("d.asn > \(value)")
    }
    recordFilter("asn")
  }

  // MARK: - Dates

  /// - Parameter isDay: The column holds the calendar day (`document.created`)
  ///   instead of an instant.
  private mutating func add(
    _ argument: FilterState.DateFilter.Argument, column: SQL, name: String, isDay: Bool = false
  ) {
    switch argument {
    case .any:
      return
    case .between(let start, let end):
      guard start != nil || end != nil else { return }
      // Both days are included: the half-open range from the first one's
      // start to the start of the day after the last.
      addRange(
        column: column, from: start.flatMap { day($0) }, to: end.flatMap { day($0, offset: 1) },
        isDay: isDay)
    case .range(let range):
      guard let interval = interval(of: range, isDay: isDay) else {
        return recordFilter(name, unsupported: .otherRules)
      }
      addRange(column: column, from: interval.start, to: interval.end, isDay: isDay)
    }
    recordFilter(name)
  }

  /// The start of the calendar day `date` names, `offset` days on. A filter's
  /// date is its day at midnight UTC, as the request writes it.
  private func day(_ date: Date, offset: Int = 0) -> Date? {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = .gmt
    let components = utc.dateComponents([.year, .month, .day], from: date)
    guard let start = calendar.date(from: components) else { return nil }
    return calendar.date(byAdding: .day, value: offset, to: start)
  }

  /// The half-open range from `start` to `end`. For a day column both are
  /// midnights in `calendar`, so the days they name bound the same range.
  private mutating func addRange(column: SQL, from start: Date?, to end: Date?, isDay: Bool) {
    func bound(_ date: Date) -> SQL {
      isDay
        ? "\(DocumentDay(date, calendar: calendar))"
        : "\(date.timeIntervalSinceReferenceDate)"
    }
    if let start {
      conditions.append("\(column) >= \(bound(start))")
    }
    if let end {
      conditions.append("\(column) < \(bound(end))")
    }
  }

  /// - Parameter isDay: The range bounds days instead of instants: "within"
  ///   then runs from a day through today instead of from an instant to now.
  func interval(
    of range: FilterState.DateFilter.Range, isDay: Bool = true
  ) -> (start: Date?, end: Date?)? {
    let today = calendar.startOfDay(for: now)
    func whole(_ component: Calendar.Component, back: Int = 0) -> (start: Date?, end: Date?)? {
      guard let reference = calendar.date(byAdding: component, value: -back, to: now),
        let interval = calendar.dateInterval(of: component, for: reference)
      else { return nil }
      return (interval.start, interval.end)
    }
    switch range {
    case .within(let num, let interval):
      let component: Calendar.Component =
        switch interval {
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
      // Up to now, as the request's range ends: nothing dated in the future.
      guard
        let start = calendar.date(
          byAdding: component, value: -abs(num), to: isDay ? today : now),
        let end = isDay ? calendar.date(byAdding: .day, value: 1, to: today) : now
      else { return nil }
      return (start, end)
    case .today: return whole(.day)
    case .yesterday: return whole(.day, back: 1)
    case .currentMonth: return whole(.month)
    case .currentYear: return whole(.year)
    case .previousWeek: return whole(.weekOfYear, back: 1)
    case .previousMonth: return whole(.month, back: 1)
    case .previousYear: return whole(.year, back: 1)
    case .previousQuarter:
      let components = calendar.dateComponents([.year, .month], from: now)
      guard let year = components.year, let month = components.month,
        let end = calendar.date(
          from: DateComponents(year: year, month: (month - 1) / 3 * 3 + 1, day: 1)),
        let start = calendar.date(byAdding: .month, value: -3, to: end)
      else { return nil }
      return (start, end)
    }
  }

  // MARK: - Text search

  /// Set ``textSearch`` from the search text, or mark the search unsupported.
  /// Adds no condition.
  private mutating func parseSearch(text: String, mode: FilterState.SearchMode, sentAsQuery: Bool) {
    guard !text.isEmpty else { return }
    let fields: (title: Bool, content: Bool)
    switch mode {
    case .title: fields = (true, false)
    case .content: fields = (false, true)
    case .titleContent: fields = (true, true)
    case .advanced: return recordFilter("advancedSearch", unsupported: .advancedSearch)
    }
    guard !sentAsQuery else { return recordFilter("searchAsQuery", unsupported: .advancedSearch) }
    recordFilter("search")
    let needles = SimpleSearchAnalyzer.terms(text)
    // Without a term the server matches every document.
    guard !needles.isEmpty else { return }
    if fields.content, needles.contains(where: { $0.count < 2 }) {
      return markUnsupported(.shortSearch)
    }
    textSearch = TextSearch(needles: needles, inTitle: fields.title, inContent: fields.content)
  }

  // MARK: - Custom fields

  private mutating func add(_ query: CustomFieldQuery) {
    guard query != .any else { return }
    if let sql = condition(for: query) {
      conditions.append(sql)
      recordFilter("customField")
    } else {
      recordFilter("customField", unsupported: .customFields)
    }
  }

  private func condition(for query: CustomFieldQuery) -> SQL? {
    switch query {
    case .any:
      return "1"
    case .op(let content):
      guard !content.args.isEmpty else { return nil }
      var parts: [SQL] = []
      for arg in content.args {
        guard let part = condition(for: arg) else { return nil }
        parts.append(part)
      }
      return "(\(parts.joined(separator: content.op == .and ? " AND " : " OR ")))"
    case .expr(let content):
      return condition(for: content)
    }
  }

  /// One `[field, operator, value]` atom: the document has an instance of the
  /// field whose value satisfies the operator.
  private func condition(for expr: ExprContent) -> SQL? {
    func instance(_ predicate: SQL = "1") -> SQL {
      """
      d.id IN (SELECT cf.document_id FROM document_custom_field cf \
      WHERE cf.server_id = \(serverID) AND cf.field_id = \(expr.id) AND \(predicate))
      """
    }
    // The column holds the value as JSON. `->> '$'` reads it as an SQL value:
    // a JSON string as TEXT, a number as INTEGER or REAL, true and false as 1
    // and 0, null as NULL.
    let value: SQL = "cf.value ->> '$'"

    switch expr.op {
    case .exists:
      guard case .string(let flag) = expr.arg, let exists = Self.flag(flag) else { return nil }
      return exists ? instance() : "NOT \(instance())"
    case .isnull:
      guard case .string(let flag) = expr.arg, let isNull = Self.flag(flag) else { return nil }
      return instance(isNull ? "\(value) IS NULL" : "\(value) IS NOT NULL")
    case .contains:
      return nil
    case .exact, .gt, .gte, .lt, .lte, .in, .icontains:
      break
    }

    guard let dataType = customFields[expr.id] else { return nil }
    let comparison: SQL? =
      switch expr.op {
      case .exact: "="
      case .gt: ">"
      case .gte: ">="
      case .lt: "<"
      case .lte: "<="
      default: nil
      }

    switch (dataType, expr.op, expr.arg) {
    case (.boolean, .exact, .string(let flag)):
      guard let flag = Self.flag(flag) else { return nil }
      return instance("\(value) = \(flag ? 1 : 0)")

    case (.integer, _, _), (.float, _, _):
      guard let comparison, let number = Self.number(expr.arg) else { return nil }
      return instance("\(value) \(comparison) \(number)")

    // ISO dates and option ids compare as the strings they are stored as.
    // The server also takes a relative date ("today") and an option's label,
    // which have no translation.
    case (.date, _, .string(let text)):
      guard let comparison, Self.isISODay(text) else { return nil }
      return instance("\(value) \(comparison) \(text)")

    case (.select, .exact, .string(let text)):
      guard selectOptions[expr.id]?.contains(text) == true else { return nil }
      return instance("\(value) = \(text)")

    case (.select, .in, .array(let options)):
      let texts = options.compactMap { if case .string(let text) = $0 { text } else { nil } }
      guard !texts.isEmpty, texts.count == options.count,
        selectOptions[expr.id]?.isSuperset(of: texts) == true
      else { return nil }
      return instance("\(value) IN \(texts)")

    case (.string, .exact, .string(let text)), (.url, .exact, .string(let text)),
      (.longText, .exact, .string(let text)):
      return instance("\(value) = \(text)")

    case (.string, .icontains, .string(let text)), (.url, .icontains, .string(let text)),
      (.longText, .icontains, .string(let text)):
      return instance("\(value) LIKE \(Self.likePattern(containing: text)) ESCAPE '\\'")

    default:
      return nil
    }
  }

  private static func isISODay(_ text: String) -> Bool {
    text.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil
  }

  private static func flag(_ value: String) -> Bool? {
    switch value {
    case "1", "true": true
    case "0", "false": false
    default: nil
    }
  }

  private static func number(_ argument: CustomFieldQuery.Argument) -> Double? {
    switch argument {
    case .integer(let value): Double(value)
    case .number(let value): value
    case .string(let value): Double(value)
    case .array: nil
    }
  }

  private static func likePattern(containing text: String) -> String {
    var escaped = ""
    for character in text {
      if "\\%_".contains(character) { escaped.append("\\") }
      escaped.append(character)
    }
    return "%\(escaped)%"
  }

  // MARK: - Order

  private static func order(field: SortField, descending: Bool) -> SQL {
    func name(of table: String, column: SQL) -> SQL {
      """
      (SELECT e.name FROM \(sql: table) e WHERE e.server_id = d.server_id \
      AND e.id = \(column)) COLLATE NOCASE
      """
    }
    let expression: SQL? =
      switch field {
      case .created: created
      case .added: added
      case .modified: modified
      case .asn: "d.asn"
      case .title: "d.title COLLATE NOCASE"
      case .pageCount: "d.page_count"
      case .notes: "d.notes_count"
      case .owner: owner
      case .correspondent: name(of: "correspondent", column: correspondent)
      case .documentType: name(of: "document_type", column: documentType)
      case .storagePath: name(of: "storage_path", column: storagePath)
      case .other("id"): "d.id"
      // Relevance and custom field order have no local equivalent.
      case .score, .customField, .other: nil
      }
    guard let expression else {
      return "\(created) DESC, d.id ASC"
    }
    // The id tiebreak is the one the list request sends (`ordering=<field>,id`).
    return descending
      ? "\(expression) DESC NULLS FIRST, d.id ASC" : "\(expression) ASC NULLS LAST, d.id ASC"
  }

  // MARK: - SQL

  private var matching: SQL {
    let all: [SQL] = ["d.server_id = \(serverID)"] + conditions.map { "(\($0))" }
    return "FROM document d WHERE \(all.joined(separator: " AND "))"
  }

  /// The matching documents' whole rows in order, the first `limit` if given.
  func rows(limit: Int? = nil) -> SQLRequest<Row> {
    var sql: SQL = "SELECT d.* \(matching) ORDER BY \(order)"
    if let limit { sql += " LIMIT \(limit)" }
    return SQLRequest(literal: sql)
  }

  /// Every cached document of the server: id, `modified`, and whether it
  /// matches. Unordered.
  var membership: SQLRequest<Row> {
    let matches: SQL =
      conditions.isEmpty ? "1" : conditions.map { "(\($0))" }.joined(separator: " AND ")
    return SQLRequest(
      literal: """
        SELECT d.id, d.modified, COALESCE(\(matches), 0) FROM document d \
        WHERE d.server_id = \(serverID)
        """)
  }

  /// How many documents match.
  var count: SQLRequest<Int> {
    SQLRequest(literal: "SELECT COUNT(*) \(matching)")
  }
}
