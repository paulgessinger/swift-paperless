import AppShared
import DataModel
import Foundation
import Networking
import SwiftUI
import Testing

@testable import Paperless

/// Each test states the behavior we want; `withKnownIssue` marks the current bug.
@MainActor
@Suite(.serialized)
struct CustomFieldFilterKnownIssueTests {
  static let fields: [CustomField] = [
    CustomField(id: 1, name: "Float", dataType: .float),
    CustomField(id: 2, name: "Integer", dataType: .integer),
    CustomField(
      id: 3, name: "Select 1", dataType: .select,
      extraData: .init(selectOptions: [.init(id: "a1", label: "A1"), .init(id: "a2", label: "A2")])),
    CustomField(
      id: 4, name: "Select 2", dataType: .select,
      extraData: .init(selectOptions: [.init(id: "b1", label: "B1"), .init(id: "b2", label: "B2")])),
    CustomField(id: 5, name: "String", dataType: .string),
  ]

  private func open(_ query: Box<CustomFieldQuery>) async throws -> ViewHost {
    let store = try await customFieldStore(Self.fields)
    let host = try await ViewHost(
      NavigationStack { CustomFieldQueryEditView(query: query.binding) }.environment(store))
    await host.settle()
    return host
  }

  /// Opens the editor of the only condition in a one-group query.
  private func openCondition(_ query: Box<CustomFieldQuery>) async throws -> ViewHost {
    let host = try await open(query)
    try await host.tap(row: 0)
    try await host.tap(row: 0)
    return host
  }

  private func query(_ json: String) throws -> Box<CustomFieldQuery> {
    Box(try #require(CustomFieldQuery(rawValue: json)))
  }

  @Test("Opening a condition that needs no conversion changes nothing")
  func control() async throws {
    let json = #"["OR",[[1,"gt",6.5]]]"#
    let query = try query(json)
    let host = try await openCondition(query)
    #expect(host.textFields.first?.text == "6.5")
    #expect(query.value.rawValue == json)
  }

  @Test("Opening a float condition keeps its whole-number argument")
  func wholeNumberKept() async throws {
    let json = #"["OR",[[1,"gt",6]]]"#
    let query = try query(json)
    let host = try await openCondition(query)
    try #require(host.textFields.count == 1)
    withKnownIssue {
      #expect(query.value.rawValue == json)
    }
  }

  @Test("Switching between select fields drops the old field's option")
  func selectSwitch() async throws {
    let query = try query(#"["OR",[[3,"exact","a2"]]]"#)
    let host = try await openCondition(query)
    query.value = .op(.or, [.expr(4, .exact, .string("a2"))])
    await host.settle()
    withKnownIssue {
      #expect(query.value.rawValue != #"["OR",[[4,"exact","a2"]]]"#)
    }
  }

  @Test("A number argument can be cleared", arguments: [1, 2] as [UInt])
  func clearNumber(fieldID: UInt) async throws {
    let query = try query(#"["OR",[[\#(fieldID),"gt",\#(fieldID == 1 ? "6.5" : "6")]]]"#)
    let host = try await openCondition(query)
    let field = try #require(host.textFields.first)
    await host.clear(field)
    withKnownIssue {
      #expect(field.text == "")
    }
  }

  @Test("A decimal comma can be typed into a float argument")
  func decimalComma() async throws {
    let store = try await customFieldStore(Self.fields)
    let query = try query(#"["OR",[[1,"gt",6.5]]]"#)
    let host = try await ViewHost(
      NavigationStack { CustomFieldQueryEditView(query: query.binding) }
        .environment(store)
        .environment(\.locale, Locale(identifier: "de_DE")))
    await host.settle()
    try await host.tap(row: 0)
    try await host.tap(row: 0)
    let field = try #require(host.textFields.first)
    withKnownIssue {
      #expect(field.text == "6,5")
    }
  }

  @Test("A single condition without a group can be edited")
  func topLevelCondition() async throws {
    let grouped = try await open(try query(#"["OR",[[5,"exact","x"]]]"#))
    let groupedRows = grouped.rows.count
    let single = try await open(try query(#"[5,"exact","x"]"#))
    withKnownIssue {
      #expect(single.rows.count == groupedRows)
    }
  }

  // MARK: Validation

  /// Counts the validation requests and holds them until `release()`.
  private actor Gate {
    private(set) var requests = 0
    private var open: Bool
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(open: Bool) { self.open = open }

    func enter() async {
      requests += 1
      guard !open else { return }
      await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
      open = true
      waiting.forEach { $0.resume() }
      waiting = []
    }
  }

  /// Opens the filter sheet at its group screen, where the AND/OR picker is.
  private func openFilter(
    _ query: Box<CustomFieldQuery>, gate: Gate
  ) async throws -> (ViewHost, (Int) -> Void) {
    let store = try await customFieldStore(Self.fields)
    store.previewRepository(as: TransientRepository.self).onRequest = { name in
      if name == "fetch" { await gate.enter() }
    }
    let host = try await ViewHost(CustomFieldFilterView(query: query.binding).environment(store))
    await host.settle()
    try await host.tap(row: 0)
    let picker = try #require(host.all(UISegmentedControl.self).first)
    return (
      host,
      { index in
        picker.selectedSegmentIndex = index
        picker.sendActions(for: .valueChanged)
      }
    )
  }

  @Test(
    "Quick edits validate only the final query",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/835", id: 835))
  func quickEditsValidateOnce() async throws {
    let query = try query(#"["OR",[[5,"exact","x"]]]"#)
    let gate = Gate(open: true)
    let (host, select) = try await openFilter(query, gate: gate)
    select(0)
    await host.settle(.milliseconds(300))
    select(1)
    await host.settle(.milliseconds(300))
    select(0)
    await host.settle(.seconds(4))
    let requests = await gate.requests
    #expect(query.value.rawValue == #"["AND",[[5,"exact","x"]]]"#)
    withKnownIssue {
      #expect(requests == 1)
    }
  }

  @Test(
    "A reply for an earlier query does not apply a later one",
    .bug("https://github.com/paulgessinger/swift-paperless/issues/835", id: 835))
  func staleReplyDoesNotApplyNewerQuery() async throws {
    let original = #"["OR",[[5,"exact","x"]]]"#
    let query = try query(original)
    let gate = Gate(open: false)
    let (host, select) = try await openFilter(query, gate: gate)
    // AND is in flight, held by the gate, when the user goes back to OR.
    select(0)
    await host.settle(.milliseconds(2500))
    #expect(await gate.requests == 1)
    select(1)
    await host.settle(.milliseconds(300))
    // A marker, so that a write by the sheet is visible.
    query.value = .any
    await gate.release()
    await host.settle(.milliseconds(500))
    // OR's own request hasn't been sent yet, so nothing may have applied it.
    #expect(await gate.requests == 1)
    withKnownIssue {
      #expect(query.value.rawValue != original)
    }
  }
}
