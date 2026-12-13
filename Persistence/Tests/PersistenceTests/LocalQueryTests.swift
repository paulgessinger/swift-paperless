import Common
import DataModel
import Foundation
import Testing

@testable import Persistence

/// Answering a filter from the cached rows: each rule against the meaning the
/// server gives it, the order, and the rules that make a query unsupported.
@Suite("Local query")
struct LocalQueryTests {
  private let server = UUID()
  private let calendar = Calendar.current

  private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
  }

  private func doc(
    _ id: UInt, title: String? = nil, asn: UInt? = nil, documentType: UInt? = nil,
    correspondent: UInt? = nil, created: Date? = nil, tags: [UInt] = [], added: Date? = nil,
    modified: Date? = nil, owner: Owner = .none, pageCount: Int? = nil,
    customFields: [CustomFieldRawEntry] = []
  ) -> Document {
    Document(
      id: id, title: title ?? "d\(id)", asn: asn, documentType: documentType,
      correspondent: correspondent, created: created ?? day(2024, 1, 1), tags: tags,
      added: added, modified: modified, owner: owner, pageCount: pageCount,
      customFields: CustomFieldRawEntryList(customFields))
  }

  private func correspondent(_ id: UInt, _ name: String) -> Correspondent {
    Correspondent(
      id: id, documentCount: 0, lastCorrespondence: nil, name: name, slug: name,
      matchingAlgorithm: .none, match: "", isInsensitive: false)
  }

  private func field(_ id: UInt, _ dataType: CustomFieldDataType) -> CustomField {
    CustomField(id: id, name: "f\(id)", dataType: dataType)
  }

  /// A filter sorted by id, so expectations read in id order.
  private func filter(_ configure: (inout FilterState) -> Void = { _ in }) -> FilterState {
    var filter = FilterState.empty
    filter.sorting = .init(field: .other("id"), order: .ascending)
    configure(&filter)
    return filter
  }

  private func result(
    _ database: Database, _ filter: FilterState, searchApi: FilterState.SearchApi = .tantivy
  ) async throws -> LocalQueryResult? {
    var iterator = database.observeLocalDocuments(
      matching: filter, searchApi: searchApi, serverID: server, limit: 100
    ).makeAsyncIterator()
    return try await iterator.next()
  }

  private func ids(
    _ database: Database, _ filter: FilterState, searchApi: FilterState.SearchApi = .tantivy
  ) async throws -> [UInt]? {
    guard case .answered(let local) = try await result(database, filter, searchApi: searchApi)
    else { return nil }
    return local.documents.map(\.id).sorted()
  }

  private func unsupported(_ database: Database, _ filter: FilterState) async throws
    -> Set<LocalQueryUnsupportedReason>
  {
    guard case .unsupported(let reasons) = try await result(database, filter) else { return [] }
    return reasons
  }

  // MARK: - Elements and tags

  @Test("Correspondent: any of, none of (keeping unassigned), not assigned")
  func correspondentRules() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [doc(1, correspondent: 5), doc(2, correspondent: 6), doc(3)])

    #expect(try await ids(database, filter { $0.correspondent = .anyOf(ids: [5, 6]) }) == [1, 2])
    #expect(try await ids(database, filter { $0.correspondent = .noneOf(ids: [5]) }) == [2, 3])
    #expect(try await ids(database, filter { $0.correspondent = .notAssigned }) == [3])
  }

  @Test("Document type, storage path and owner use the same rules")
  func otherElements() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [
        doc(1, documentType: 2, owner: .user(7)), doc(2, owner: .user(8)), doc(3, documentType: 3),
      ])

    #expect(try await ids(database, filter { $0.documentType = .anyOf(ids: [2]) }) == [1])
    #expect(try await ids(database, filter { $0.documentType = .notAssigned }) == [2])
    #expect(try await ids(database, filter { $0.owner = .anyOf(ids: [7, 8]) }) == [1, 2])
    #expect(try await ids(database, filter { $0.owner = .noneOf(ids: [7]) }) == [2, 3])
    #expect(try await ids(database, filter { $0.owner = .notAssigned }) == [3])
    #expect(try await ids(database, filter { $0.storagePath = .notAssigned }) == [1, 2, 3])
  }

  @Test("Tags: all of with exclusions, any of, not assigned")
  func tagRules() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [doc(1, tags: [1, 2]), doc(2, tags: [1]), doc(3, tags: [3]), doc(4)])

    #expect(
      try await ids(database, filter { $0.tags = .allOf(include: [1, 2], exclude: []) }) == [1])
    #expect(
      try await ids(database, filter { $0.tags = .allOf(include: [1], exclude: [2]) }) == [2])
    #expect(
      try await ids(database, filter { $0.tags = .allOf(include: [], exclude: [1]) }) == [3, 4])
    #expect(try await ids(database, filter { $0.tags = .anyOf(ids: [2, 3]) }) == [1, 3])
    #expect(try await ids(database, filter { $0.tags = .notAssigned }) == [4])
  }

  @Test("ASN comparisons never match a document without one")
  func asnRules() async throws {
    let database = try Database.seeded(
      serverID: server, documents: [doc(1, asn: 10), doc(2, asn: 20), doc(3)])

    #expect(try await ids(database, filter { $0.asn = .equalTo(10) }) == [1])
    #expect(try await ids(database, filter { $0.asn = .greaterThan(10) }) == [2])
    #expect(try await ids(database, filter { $0.asn = .lessThan(20) }) == [1])
    #expect(try await ids(database, filter { $0.asn = .isNull }) == [3])
    #expect(try await ids(database, filter { $0.asn = .isNotNull }) == [1, 2])
  }

  @Test("Rules combine as AND, on this server's rows only")
  func combination() async throws {
    let other = UUID()
    let database = try Database.seeded(
      serverID: server,
      documents: [doc(1, correspondent: 5, tags: [1]), doc(2, correspondent: 5), doc(3, tags: [1])])
    try FileFixtures.addServer(other, to: database)
    try await database.upsertDocuments([doc(9, correspondent: 5, tags: [1])], serverID: other)

    let both = filter {
      $0.correspondent = .anyOf(ids: [5])
      $0.tags = .anyOf(ids: [1])
    }
    #expect(try await ids(database, both) == [1])
    #expect(try await ids(database, filter()) == [1, 2, 3])
  }

  @Test("The membership splits this server's cached documents into matched and not")
  func membership() async throws {
    let other = UUID()
    let database = try Database.seeded(
      serverID: server,
      documents: [doc(1, correspondent: 5), doc(2, modified: day(2024, 3, 1)), doc(3)])
    try FileFixtures.addServer(other, to: database)
    try await database.upsertDocuments([doc(9)], serverID: other)

    let answer = try #require(
      try await database.localMembership(
        matching: filter { $0.correspondent = .anyOf(ids: [5]) }, searchApi: .tantivy,
        serverID: server))
    #expect(answer.matches.map(\.id) == [1])
    #expect(
      Set(answer.others.map(\.id)) == [2, 3]
        && answer.others.first { $0.id == 2 }?.modified == day(2024, 3, 1))
  }

  // MARK: - Dates

  @Test("A date range includes both of its days")
  func dateRange() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [
        doc(1, created: day(2024, 3, 9)), doc(2, created: day(2024, 3, 10)),
        doc(3, created: day(2024, 3, 12)), doc(4, created: day(2024, 3, 13)),
        doc(5, added: day(2024, 3, 12, hour: 23)), doc(6, added: day(2024, 3, 13, hour: 1)),
      ])

    // The rule's value is the day as the request writes it (UTC).
    func wire(_ year: Int, _ month: Int, _ day: Int) -> Date {
      var utc = Calendar(identifier: .gregorian)
      utc.timeZone = .gmt
      return utc.date(from: DateComponents(year: year, month: month, day: day))!
    }
    let created = filter {
      $0.date.created = .between(start: wire(2024, 3, 10), end: wire(2024, 3, 12))
    }
    #expect(try await ids(database, created) == [2, 3])

    let added = filter { $0.date.added = .between(start: nil, end: wire(2024, 3, 12)) }
    #expect(try await ids(database, added) == [5])
  }

  @Test("Relative ranges are resolved on the device")
  func relativeRanges() async throws {
    let now = Date()
    func ago(_ component: Calendar.Component, _ value: Int) -> Date {
      calendar.date(byAdding: component, value: -value, to: now)!
    }
    let database = try Database.seeded(
      serverID: server,
      documents: [
        doc(1, created: calendar.startOfDay(for: now)),
        doc(2, created: calendar.startOfDay(for: ago(.day, 1))),
        doc(3, created: calendar.startOfDay(for: ago(.day, 5))),
        doc(4, created: calendar.startOfDay(for: ago(.year, 2))),
        doc(5, created: calendar.startOfDay(for: ago(.day, -30)), added: ago(.day, -30)),
        doc(6, created: day(2000, 1, 1), added: ago(.hour, 1)),
        doc(7, created: day(2000, 1, 1), added: ago(.day, 8)),
      ])

    #expect(try await ids(database, filter { $0.date.created = .range(.today) }) == [1])
    #expect(try await ids(database, filter { $0.date.created = .range(.yesterday) }) == [2])
    #expect(
      try await ids(
        database, filter { $0.date.created = .range(.within(num: -1, interval: .week)) })
        == [1, 2, 3])
    #expect(
      try await ids(
        database, filter { $0.date.created = .range(.within(num: -3, interval: .year)) })
        == [1, 2, 3, 4])
    // An instant counts from this time a week ago, up to now.
    #expect(
      try await ids(database, filter { $0.date.added = .range(.within(num: -1, interval: .week)) })
        == [6])
  }

  @Test("The previous quarter of a first quarter is the last one of the year before")
  func previousQuarter() throws {
    let plan = LocalQueryPlan(
      filter: .empty, searchApi: .tantivy, serverID: server, customFields: [:],
      calendar: calendar,
      now: day(2025, 2, 14))
    let interval = try #require(plan.interval(of: .previousQuarter))
    #expect(interval.start == day(2024, 10, 1))
    #expect(interval.end == day(2025, 1, 1))
  }

  // MARK: - Custom fields

  @Test("Custom field conditions by field type")
  func customFields() async throws {
    let database = try Database.seeded(
      serverID: server,
      customFields: [
        field(1, .integer), field(2, .string), field(3, .boolean),
        CustomField(
          id: 4, name: "f4", dataType: .select,
          extraData: .init(
            selectOptions: ["opt-a", "opt-b", "opt-c"].map { .init(id: $0, label: "Label \($0)") })),
        field(5, .date),
      ],
      documents: [
        doc(
          1,
          customFields: [
            .init(field: 1, value: .integer(5)), .init(field: 2, value: .string("Invoice 100%")),
            .init(field: 3, value: .boolean(true)), .init(field: 4, value: .string("opt-a")),
            .init(field: 5, value: .string("2024-03-10")),
          ]),
        doc(
          2,
          customFields: [
            .init(field: 1, value: .integer(9)), .init(field: 2, value: .none),
            .init(field: 4, value: .string("opt-b")),
          ]),
        doc(3),
      ])

    func query(_ query: CustomFieldQuery) async throws -> [UInt]? {
      try await ids(database, filter { $0.customField = query })
    }
    #expect(try await query(.expr(1, .exists, .string("true"))) == [1, 2])
    #expect(try await query(.expr(1, .exists, .string("false"))) == [3])
    // "Is null" is a field that is there with no value, not a missing field.
    #expect(try await query(.expr(2, .isnull, .string("true"))) == [2])
    #expect(try await query(.expr(1, .gt, .integer(5))) == [2])
    #expect(try await query(.expr(1, .lte, .integer(5))) == [1])
    #expect(try await query(.expr(2, .icontains, .string("invoice 100%"))) == [1])
    #expect(try await query(.expr(2, .icontains, .string("100_"))) == [])
    #expect(try await query(.expr(3, .exact, .string("true"))) == [1])
    #expect(try await query(.expr(4, .in, .array([.string("opt-b"), .string("opt-c")]))) == [2])
    #expect(try await query(.expr(5, .gte, .string("2024-03-01"))) == [1])
    // The server resolves these; the device does not.
    #expect(try await query(.expr(5, .lte, .string("today"))) == nil)
    #expect(try await query(.expr(4, .exact, .string("Label opt-a"))) == nil)
    #expect(try await query(.expr(4, .in, .array([.string("opt-a"), .string("other")]))) == nil)
    #expect(
      try await query(
        .op(.or, [.expr(1, .exact, .integer(9)), .expr(3, .exact, .string("true"))])) == [1, 2])
    #expect(
      try await query(
        .op(.and, [.expr(1, .exists, .string("true")), .expr(4, .exact, .string("opt-a"))]))
        == [1])
  }

  // MARK: - Order

  @Test("Sorts by the list's field, ties by id, missing values last when ascending")
  func order() async throws {
    let database = try Database.seeded(
      serverID: server,
      correspondents: [correspondent(5, "beta"), correspondent(6, "Alpha")],
      documents: [
        doc(1, title: "b", asn: 2, correspondent: 5, created: day(2024, 1, 2)),
        doc(2, title: "A", correspondent: 6, created: day(2024, 1, 1)),
        doc(3, title: "c", asn: 1, created: day(2024, 1, 2)),
      ])

    func sorted(_ field: SortField, _ order: DataModel.SortOrder) async throws -> [UInt]? {
      var iterator = database.observeLocalDocuments(
        matching: filter { $0.sorting = .init(field: field, order: order) }, searchApi: .tantivy,
        serverID: server, limit: 10
      ).makeAsyncIterator()
      guard case .answered(let local) = try await iterator.next() else { return nil }
      return local.documents.map(\.id)
    }
    #expect(try await sorted(.created, .descending) == [1, 3, 2])
    #expect(try await sorted(.created, .ascending) == [2, 1, 3])
    #expect(try await sorted(.title, .ascending) == [2, 1, 3])
    #expect(try await sorted(.asn, .ascending) == [3, 1, 2])
    #expect(try await sorted(.asn, .descending) == [2, 1, 3])
    #expect(try await sorted(.correspondent, .ascending) == [2, 1, 3])
    // No local equivalent: newest first.
    #expect(try await sorted(.score, .ascending) == [1, 3, 2])
  }

  // MARK: - Text search

  private func storeText(_ database: Database, _ id: UInt, _ text: String) async throws {
    try await database.recordFile(
      FileFixtures.key(server, id, .content), documentID: id, size: 10,
      modified: FileFixtures.date(1), checksum: ContentStore.checksum(of: text),
      storedAt: FileFixtures.date(1), lastAccessedAt: nil, text: text)
  }

  private func search(_ text: String, _ mode: FilterState.SearchMode) -> FilterState {
    filter {
      $0.searchText = text
      $0.searchMode = mode
    }
  }

  @Test("A title search needs each term in a word of the title, folded, and no stored texts")
  func titleSearch() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [
        doc(1, title: "Stromrechnung März"), doc(2, title: "Rechnung 2024-03"),
        doc(3, title: "Vertrag"),
      ])

    #expect(try await ids(database, search("rechnung", .title)) == [1, 2])
    #expect(try await ids(database, search("RECH marz", .title)) == [1])
    // A word of the search doesn't span two words of the title.
    #expect(try await ids(database, search("rechnungmarz", .title)) == [])
    // Digits in a search of several terms match at a boundary only.
    #expect(try await ids(database, search("rechnung 03", .title)) == [2])
    #expect(try await ids(database, search("rechnung 3", .title)) == [])
    #expect(try await ids(database, search("3", .title)) == [2])
  }

  @Test("A title and content search finds each term in either, once every text is indexed")
  func titleContentSearch() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [doc(1, title: "Rechnung"), doc(2, title: "Vertrag"), doc(3, title: "Brief")])
    try await storeText(database, 1, "Stadtwerke Strom")
    try await storeText(database, 2, "Rechnung der Stadtwerke")

    #expect(try await unsupported(database, search("stadtwerke", .titleContent)) == [.textSearch])
    #expect(try await ids(database, search("brief", .title)) == [3])

    try await storeText(database, 3, "")
    #expect(try await ids(database, search("stadtwerke", .titleContent)) == [1, 2])
    #expect(try await ids(database, search("rechnung werke", .titleContent)) == [1, 2])
    #expect(try await ids(database, search("rechnung strom", .titleContent)) == [1])
    #expect(try await ids(database, search("brief", .titleContent)) == [3])
    #expect(try await ids(database, search("stadtwerke", .content)) == [1, 2])
    #expect(try await ids(database, search("rechnung", .content)) == [2])
    #expect(
      try await ids(database, search("strom", .titleContent).with { $0.owner = .anyOf(ids: [9]) })
        == [])
  }

  @Test("A search of the texts needs terms of two characters; a title search does not")
  func oneCharacterSearch() async throws {
    let database = try Database.seeded(serverID: server, documents: [doc(1, title: "Brief")])
    try await storeText(database, 1, "Strom")

    #expect(try await unsupported(database, search("s", .content)) == [.shortSearch])
    #expect(try await unsupported(database, search("strom s", .titleContent)) == [.shortSearch])
    #expect(try await ids(database, search("st", .content)) == [1])
    #expect(try await ids(database, search("b", .title)) == [1])
  }

  @Test("A replaced text is searched as it is now")
  func replacedText() async throws {
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    try await storeText(database, 1, "abc")
    #expect(try await ids(database, search("abc", .content)) == [1])

    try await storeText(database, 1, "def")
    #expect(try await ids(database, search("abc", .content)) == [])
    #expect(try await ids(database, search("def", .content)) == [1])
  }

  @Test(
    "A search next to a relative date range is unsupported where the request folds it into the query"
  )
  func searchWithRelativeRange() async throws {
    let database = try Database.seeded(serverID: server, documents: [doc(1, title: "Brief")])
    let filter = search("brief", .title).with { $0.date.created = .range(.currentYear) }

    // A 3.x server gets `query=brief,created:"this year"`, matched as whole words.
    #expect(try await unsupported(database, filter) == [.advancedSearch])
    // Before 3.0 the search stays its own parameter.
    #expect(try await ids(database, filter, searchApi: .legacy) != nil)
  }

  @Test("The membership leaves out a search term of one or two characters on request")
  func shortSearch() async throws {
    let database = try Database.seeded(serverID: server, documents: [doc(1, title: "Brief")])

    #expect(try await ids(database, search("br", .title)) == [1])
    for (text, answered) in [("br", false), ("bri", true), ("brief e", false)] {
      let answer = try await database.localMembership(
        matching: search(text, .title), searchApi: .tantivy, serverID: server,
        skippingShortSearches: true)
      #expect((answer != nil) == answered)
    }
    #expect(
      try await database.localMembership(
        matching: search("br", .title), searchApi: .tantivy, serverID: server) != nil)
  }

  // MARK: - Unsupported

  @Test("A rule without a local equivalent makes the whole query unsupported")
  func unsupportedRules() async throws {
    let database = try Database.seeded(
      serverID: server, customFields: [field(1, .monetary)], documents: [doc(1)])

    #expect(
      try await unsupported(
        database,
        filter {
          $0.searchText = "invoice"
          $0.searchMode = .titleContent
        }) == [.textSearch])
    #expect(
      try await unsupported(
        database,
        filter {
          $0.searchText = "tag:foo"
          $0.searchMode = .advanced
        }) == [.advancedSearch])
    #expect(try await unsupported(database, filter { $0.duplicates = .with }) == [.otherRules])
    #expect(
      try await unsupported(database, filter { $0.customField = .expr(1, .gt, .number(5)) })
        == [.customFields])
    #expect(
      try await unsupported(database, filter { $0.customField = .expr(9, .exact, .string("x")) })
        == [.customFields])
    let moreLike = FilterRule(ruleType: .fulltextMorelike, value: .number(value: 3))
    #expect(
      try await unsupported(database, filter { $0.remaining = [moreLike].compactMap { $0 } })
        == [.otherRules])
    #expect(try await unsupported(database, filter { $0.correspondent = .anyOf(ids: [1]) }) == [])
  }

  // MARK: - Live result

  @Test("The observed result is a window of the matches and follows the rows")
  func observed() async throws {
    let database = try Database.seeded(
      serverID: server,
      documents: [doc(1, correspondent: 5), doc(2), doc(3, correspondent: 5)])
    let stream = database.observeLocalDocuments(
      matching: filter { $0.correspondent = .anyOf(ids: [5]) }, searchApi: .tantivy,
      serverID: server, limit: 1)
    var iterator = stream.makeAsyncIterator()

    guard case .answered(let first)? = try await iterator.next() else {
      Issue.record("expected a result")
      return
    }
    #expect(first.documents.map(\.id) == [1])
    #expect(first.totalCount == 2)

    try await database.upsertDocuments([doc(1)], serverID: server)
    guard case .answered(let second)? = try await iterator.next() else {
      Issue.record("expected a result")
      return
    }
    #expect(second.documents.map(\.id) == [3])
    #expect(second.totalCount == 1)
  }

  @Test("An unsupported filter is observed as such")
  func observedUnsupported() async throws {
    let database = try Database.seeded(serverID: server, documents: [doc(1)])
    let stream = database.observeLocalDocuments(
      matching: filter { $0.duplicates = .with }, searchApi: .tantivy, serverID: server, limit: 10)
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == .unsupported([.otherRules]))
  }
}
