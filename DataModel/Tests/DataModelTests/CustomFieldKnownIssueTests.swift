import Foundation
import Testing

@testable import DataModel

/// Each test states the behavior we want. `withKnownIssue` keeps the suite green
/// and starts failing once the bug is fixed, at which point the wrapper goes.
@Suite
struct CustomFieldKnownIssueTests {
  static let fields: [UInt: CustomField] = CustomFieldInstanceTest.customFields
  static let locale = Locale(identifier: "en_US")

  /// What the document editor does to a field the user never touches.
  private func openAndSave(_ json: String) throws -> (
    before: CustomFieldRawEntryList, after: CustomFieldRawEntryList
  ) {
    let before = try JSONDecoder().decode(CustomFieldRawEntryList.self, from: Data(json.utf8))
    let instances = [CustomFieldInstance].fromRawEntries(
      before.values, customFields: Self.fields, locale: Self.locale)
    return (before, instances.rawEntries)
  }

  @Test(
    "Untouched values are written back as received",
    arguments: [
      #"[{"field": 1, "value": 5}]"#,  // whole-number float
      #"[{"field": 2, "value": null}]"#,  // unset boolean
      #"[{"field": 5, "value": "1000"}]"#,  // monetary without currency
      #"[{"field": 5, "value": "USD12.5"}]"#,  // monetary with one decimal
      #"[{"field": 7, "value": null}]"#,  // unset string
      #"[{"field": 8, "value": ""}]"#,  // empty url
      #"[{"field": 9, "value": null}]"#,  // unset document link
      #"[{"field": 10, "value": "gone"}]"#,  // select option that no longer exists
    ])
  func untouchedValueRoundTrips(json: String) throws {
    let (before, after) = try openAndSave(json)
    withKnownIssue {
      #expect(after == before)
    }
  }

  @Test("A field without a local definition survives saving")
  func unsyncedFieldSurvives() throws {
    let (before, after) = try openAndSave(
      #"[{"field": 99, "value": "not synced"}, {"field": 7, "value": "a"}]"#)
    withKnownIssue {
      #expect(after == before)
    }
  }

  // All are accepted by the server's `monetary_validator`.
  @Test("Monetary values the server accepts are valid", arguments: ["EUR-12.50", "-12.50", ""])
  func serverAcceptedMonetaryIsValid(raw: String) throws {
    let field = try #require(Self.fields[5])
    let instance = CustomFieldInstance(
      field: field, rawValue: .string(raw), locale: Self.locale)
    withKnownIssue {
      #expect(instance.isValid)
    }
  }

  #if os(macOS)
    // `Locale.current` is fixed per process, so each locale needs its own.
    @Test("Dates are written as ISO dates with a Thai locale")
    func isoDateThai() async {
      await withKnownIssue {
        await #expect(processExitsWith: .success) { Self.exitWithDateCheck(locale: "th_TH") }
      }
    }

    @Test("Dates are written as ISO dates with a Saudi locale")
    func isoDateSaudi() async {
      await withKnownIssue {
        await #expect(processExitsWith: .success) { Self.exitWithDateCheck(locale: "ar_SA") }
      }
    }

    // Guards the two tests above against failing for an unrelated reason.
    @Test("Dates are written as ISO dates with a US locale")
    func isoDateUS() async {
      await #expect(processExitsWith: .success) { Self.exitWithDateCheck(locale: "en_US") }
    }

    private static func exitWithDateCheck(locale: String) {
      UserDefaults.standard.setVolatileDomain(
        ["AppleLocale": locale], forName: UserDefaults.argumentDomain)
      guard Locale.current.identifier == locale else { exit(2) }
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = .current
      let date = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
      exit(CustomFieldInstance.dateFormatter.string(from: date) == "2026-01-01" ? 0 : 1)
    }
  #endif

  @Test(
    "Queries the server accepts can be parsed",
    arguments: [
      #"["NOT", [1, "exists", "true"]]"#,
      #"["or", [[1, "exists", "true"]]]"#,
      #"[4, "range", [1, 2]]"#,
      #"[7, "istartswith", "a"]"#,
      #"[3, "year__exact", 2025]"#,
      #"[2, "exact", true]"#,
      #"["Custom string", "exists", "true"]"#,
    ])
  func serverAcceptedQueryParses(json: String) {
    withKnownIssue {
      #expect(CustomFieldQuery(rawValue: json) != nil)
    }
  }
}
