//
//  CustomFieldFilterView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 28.06.25.
//

import AppShared
import AppViews
import Common
import DataModel
import Networking
import SwiftUI
import os

extension Binding where Value == CustomFieldQuery {
  /// Binding to the associated value when the query is an `.op` case, else `nil`.
  fileprivate var op: Binding<OpContent>? {
    Binding<OpContent>(
      unwrapping: Binding<OpContent?>(
        get: { if case .op(let content) = wrappedValue { content } else { nil } },
        set: { if let content = $0 { wrappedValue = .op(content) } }
      ))
  }

  /// Binding to the associated value when the query is an `.expr` case, else `nil`.
  fileprivate var expr: Binding<ExprContent>? {
    Binding<ExprContent>(
      unwrapping: Binding<ExprContent?>(
        get: { if case .expr(let content) = wrappedValue { content } else { nil } },
        set: { if let content = $0 { wrappedValue = .expr(content) } }
      ))
  }
}

private struct OpView: View {
  @Binding var op: OpContent

  @Environment(DocumentStore.self) private var store

  private var defaultField: CustomField? {
    store.customFields.values
      .sorted(by: {
        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }).first
  }

  @ViewBuilder
  private func rowView(for arg: Binding<CustomFieldQuery>) -> some View {
    if let op = arg.op {
      NavigationLink {
        OpView(op: op)
      } label: {
        CustomFieldQueryDisplayView(op: op.wrappedValue)
          .listRowInsets(EdgeInsets())
      }
    }
    if let expr = arg.expr, store.customFields[expr.wrappedValue.id] != nil {
      NavigationLink {
        ExprView(expr: expr)
      } label: {
        CustomFieldQueryDisplayView(expr: expr.wrappedValue)
          .listRowInsets(EdgeInsets())
      }
    }
  }

  var body: some View {
    Form {
      Section {
        ForEach(op.args.indices, id: \.self) { index in
          Group {
            let arg = $op.args[index]
            rowView(for: arg)
          }
          .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
              op.args.remove(at: index)
            } label: {
              Label(.app(.delete), systemImage: "trash")
            }
          }
        }
      } header: {
        Picker(String(localized: .customFields(.queryOperatorLabel)), selection: $op.op) {
          Text(.customFields(.queryAnd)).tag(CustomFieldQuery.LogicalOperator.and)
          Text(.customFields(.queryOr)).tag(CustomFieldQuery.LogicalOperator.or)
        }
        .pickerStyle(.segmented)
      } footer: {
      }

      Section {
        Button {
          op.args.append(.op(.or, []))
        } label: {
          Label(localized: .customFields(.addOpButtonLabel), systemImage: "curlybraces.square.fill")
        }

        Button {
          if let defaultField {
            op.args.append(.expr(defaultField.id, .exists, .string("true")))
          }
        } label: {
          Label(localized: .customFields(.addExprButtonLabel), systemImage: "plus.square.fill")
        }
        .disabled(defaultField == nil)

      } footer: {
        if defaultField == nil {
          Text(.customFields(.noCustomFields))
        }
      }

      .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }
    .animation(.spring, value: op)
  }
}

#Preview("Float") {
  @Previewable @State var expr = ExprContent(id: 1, op: .gte, arg: .number(1.2))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}

#Preview("Integer") {
  @Previewable @State var expr = ExprContent(id: 4, op: .gte, arg: .integer(2))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}

#Preview("Doc link") {
  @Previewable @State var expr = ExprContent(
    id: 9, op: .contains,
    arg: .array([
      .integer(1), .string("NOPE"), .integer(2),
    ]))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}

#Preview("Date") {
  @Previewable @State var expr = ExprContent(id: 3, op: .exact, arg: .string("2025-10-09"))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}

#Preview("Relative date") {
  @Previewable @State var expr = ExprContent(id: 3, op: .gte, arg: .string("30 days ago"))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}

private struct MultiPicker<T, Content, Label>: View
where Content: View, Label: View, T: CustomStringConvertible & Hashable {
  let content: (T) -> Content
  let label: () -> Label

  let summary: (T) -> String

  let options: [T]
  @Binding var selection: [T]

  init(
    options: [T], selection: Binding<[T]>, @ViewBuilder content: @escaping (T) -> Content,
    @ViewBuilder label: @escaping () -> Label,
    summary: @escaping (T) -> String = { $0.description }
  ) {
    self.options = options
    _selection = selection
    self.content = content
    self.label = label
    self.summary = summary
  }

  private struct OptionPickerView: View {
    let options: [T]
    @Binding var selection: [T]
    var content: (T) -> Content

    private func toggle(_ option: T) {
      if selection.contains(option) {
        selection.removeAll(where: { $0 == option })
      } else {
        selection.append(option)
      }
    }

    var body: some View {
      List {
        ForEach(options, id: \.self) { option in
          Button {
            toggle(option)
          } label: {
            HStack {
              content(option)
                .frame(maxWidth: .infinity, alignment: .leading)
              if selection.contains(option) {
                SwiftUI.Label(
                  localized: .app(.selected),
                  systemImage: "checkmark"
                )
                .labelStyle(.iconOnly)
              }
            }
          }
        }
      }
    }
  }

  var body: some View {
    NavigationLink {
      OptionPickerView(
        options: options,
        selection: $selection,
        content: content)
    } label: {
      LabeledContent {
        Text(selection.map(summary).joined(separator: ", "))
      } label: {
        label()
      }
    }
  }
}

extension MultiPicker where Label == EmptyView {
  init(
    options: [T], selection: Binding<[T]>, @ViewBuilder content: @escaping (T) -> Content,
    summary: @escaping (T) -> String = { $0.description }
  ) {
    self.init(
      options: options, selection: selection, content: content, label: { EmptyView() },
      summary: summary)
  }
}

#Preview("Select") {
  @Previewable @State var expr = ExprContent(id: 10, op: .in, arg: .array([.string("bb")]))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}

private struct WarningView<Content: View>: View {
  @ViewBuilder
  var content: () -> Content

  var body: some View {
    HStack(alignment: .top) {
      Image(systemName: "exclamationmark.triangle")

      content()
    }
    .foregroundStyle(.yellow)
    .bold()
  }
}

private struct DateArgView: View {
  typealias RelativeDate = CustomFieldQuery.RelativeDate

  let label: String
  @Binding var value: CustomFieldQuery.Argument
  let allowsRelativeDates: Bool

  private enum Mode: Hashable {
    case fixed
    case relative
  }

  private static var today: Date { Calendar.current.startOfDay(for: .now) }
  private static let defaultAmount = 30

  @FocusState private var amountFocused: Bool
  // Changing it recreates the amount field, so its text shows the amount again.
  @State private var amountFieldID = 0

  private var mode: Binding<Mode> {
    Binding(
      get: { value.relativeDate == nil ? .fixed : .relative },
      set: { mode in
        guard mode != (value.relativeDate == nil ? .fixed : .relative) else { return }
        switch mode {
        case .fixed: value.date = Self.today
        case .relative: value.relativeDate = RelativeDate(.daysAgo, amount: Self.defaultAmount)
        }
      })
  }

  var body: some View {
    let relativeDate = value.relativeDate
    // An expression the app doesn't read, such as "1 month ago" written through
    // the API. It is kept unless the user replaces it.
    if relativeDate == nil, value.date == nil, !value.text.isEmpty {
      LabeledContent(label) {
        Text(verbatim: value.text)
      }
      Button(.customFields(.queryUseFixedDate)) {
        value.date = Self.today
      }
    } else {
      if allowsRelativeDates || relativeDate != nil {
        Picker(label, selection: mode) {
          Text(.customFields(.queryDateFixed)).tag(Mode.fixed)
          Text(.customFields(.queryDateRelative)).tag(Mode.relative)
        }
        .pickerStyle(.segmented)
      }

      if let relativeDate {
        if relativeDate.unit.takesAmount {
          VStack(alignment: .leading) {
            Text(.customFields(.queryRelativeDateAmount))
              .font(.caption)
            NumberField(
              String(localized: .customFields(.queryRelativeDateAmount)),
              value: Binding(
                get: { Decimal(relativeDate.amount) },
                set: { amount in
                  // Without a number (the field was cleared), the amount stays,
                  // so the field doesn't refill with 0 while typing. Leaving
                  // the field shows the amount again.
                  if let amount = amount.flatMap({ Int("\($0)") }) {
                    value.relativeDate?.amount = amount
                  }
                }),
              fractionDigits: 0
            )
            .focused($amountFocused)
            .id(amountFieldID)
            .onChange(of: amountFocused) {
              if !amountFocused { amountFieldID += 1 }
            }
          }
        }
        Picker(
          .customFields(.queryRelativeDateUnit),
          selection: Binding(
            get: { relativeDate.unit },
            set: { unit in
              // Today has no amount of its own; leaving it starts from the
              // same default as switching to relative.
              let amount = relativeDate.unit.takesAmount ? relativeDate.amount : Self.defaultAmount
              value.relativeDate = RelativeDate(unit, amount: amount)
            })
        ) {
          ForEach(RelativeDate.Unit.allCases, id: \.self) { unit in
            Text(relativeDate.unitLabel(unit)).tag(unit)
          }
        }
      } else {
        DatePicker(
          label,
          selection: Binding(get: { value.date ?? .now }, set: { value.date = $0 }),
          displayedComponents: .date)
      }
    }
  }
}

private struct ExprArgView: View {
  let kind: CustomFieldQuery.ArgumentKind
  let field: CustomField
  @Binding var value: CustomFieldQuery.Argument
  var allowsRelativeDates = false

  private var label: String { String(localized: .customFields(.queryArgumentLabel)) }

  private func captioned(_ content: some View) -> some View {
    VStack(alignment: .leading) {
      Text(label)
        .font(.caption)
      content
    }
  }

  var body: some View {
    switch kind {
    case .toggle:
      Toggle(label, isOn: $value.isOn)
    case .text:
      captioned(TextField(label, text: $value.text))
    case .decimal, .integer:
      captioned(
        NumberField(
          label, value: $value.number,
          fractionDigits: kind == .integer ? 0 : field.dataType == .monetary ? 2 : 38))
    case .date:
      DateArgView(label: label, value: $value, allowsRelativeDates: allowsRelativeDates)
    case .option:
      Picker(label, selection: $value.text) {
        ForEach(field.extraData.selectOptions) { option in
          Text(option.label).tag(option.id)
        }
      }
    case .options:
      MultiPicker(
        options: field.extraData.selectOptions.map(\.id),
        selection: $value.strings,
        content: { Text(optionLabel($0)) },
        label: { Text(label) },
        summary: optionLabel)
    case .documents:
      DocumentSelectionView(title: label, documentIds: $value.ids, document: nil)
    }
  }

  private func optionLabel(_ id: String) -> String {
    field.extraData.selectOptions.first { $0.id == id }?.label ?? "???"
  }
}

private struct ExprView: View {
  @Binding var expr: ExprContent

  @Environment(DocumentStore.self) private var store

  private var fields: [CustomField] {
    store.customFields.values.sorted {
      $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
  }

  /// Changes the field or operator, and the argument along with them.
  private func update(_ change: (inout ExprContent) -> Void) {
    expr = expr.changing(fields: store.customFields, change)
  }

  var body: some View {
    Form {
      if let field = store.customFields[expr.id] {
        Section {
          Picker(
            .customFields(.queryFieldLabel),
            selection: Binding(get: { expr.id }, set: { id in update { $0.id = id } })
          ) {
            ForEach(fields) { field in
              Text(field.name).tag(field.id)
            }
          }

          Picker(
            .customFields(.queryOperatorLabel),
            selection: Binding(get: { expr.op }, set: { op in update { $0.op = op } })
          ) {
            ForEach(CustomFieldQuery.FieldOperator.allCases, id: \.self) { op in
              Text(op.localizedName)
                .tag(op)
                .selectionDisabled(op.argumentKind(for: field.dataType) == nil)
            }
          }

          if let kind = expr.op.argumentKind(for: field.dataType) {
            ExprArgView(
              kind: kind, field: field, value: $expr.arg,
              allowsRelativeDates: store.repository.supports(feature: .customFieldRelativeDates))
          } else {
            WarningView {
              Text(.customFields(.invalidOperatorForField))
            }
          }
        }
      }
    }
  }
}

struct CustomFieldQueryEditView<Content: View>: View {
  @Binding var query: CustomFieldQuery

  let content: () -> Content

  init(query: Binding<CustomFieldQuery>, @ViewBuilder content: @escaping () -> Content) {
    _query = query
    self.content = content
  }

  var body: some View {
    Form {
      content()

      if query != .any {
        Section {
          if let op = $query.op {
            NavigationLink {
              OpView(op: op)
            } label: {
              CustomFieldQueryDisplayView(query: query)
                .listRowInsets(EdgeInsets())
            }
          }
        }

        Section {
          Button {
            query = .any
          } label: {
            Label(
              localized: .customFields(.clearCustomFieldFilterButtonLabel),
              systemImage: "xmark.circle.fill")
          }
          .frame(maxWidth: .infinity, alignment: .center)
          .foregroundColor(.red)
        }
      } else {
        Section {
          ContentUnavailableView(
            .customFields(.anyCustomFieldQuery),
            systemImage: "line.3.horizontal.decrease")
        }

        Section {
          Button {
            query = .op(.or, [])
          } label: {
            Label(
              localized: .customFields(.addCustomFieldFilterButtonLabel),
              systemImage: "plus.circle.fill")
          }
          .frame(maxWidth: .infinity, alignment: .center)
        }
      }
    }
    .animation(.spring, value: query)
  }
}

extension CustomFieldQueryEditView where Content == EmptyView {
  init(query: Binding<CustomFieldQuery>) {
    self.init(query: query, content: { EmptyView() })
  }
}

struct CustomFieldFilterView: View {
  @Binding private var outputQuery: CustomFieldQuery

  @State private var query: CustomFieldQuery

  private enum QueryState {
    case checking
    case error
    case valid
  }

  @State private var state = QueryState.valid

  @Environment(DocumentStore.self) private var store
  @Environment(\.dismiss) private var dismiss

  init(query: Binding<CustomFieldQuery>) {
    _outputQuery = query
    _query = State(initialValue: query.wrappedValue)
  }

  private func validate() async {
    Logger.shared.info("Validating custom field query: \(query.rawValue, privacy: .public)")

    guard query != .any else {
      Logger.shared.info("Query is .any, nothing to validate")
      outputQuery = query
      state = .valid
      return
    }

    let emptyDefaultQuery = CustomFieldQuery.op(.or, [])
    guard query != emptyDefaultQuery else {
      Logger.shared.info(
        "Query is \(query.rawValue, privacy: .public), which is equivalent to .any, we'll apply that"
      )
      outputQuery = .any
      state = .valid
      return
    }

    state = .checking
    try? await Task.sleep(for: .seconds(2))

    let filterState = FilterState.empty.with {
      $0.customField = query
    }

    guard store.permissions.test(.view, for: .document) else {
      Logger.shared.info(
        "User does not have permission to view documents. Let them set filter without validation")
      outputQuery = query
      state = .valid
      return
    }

    do {
      Logger.shared.info("Requesting documents to validate custom field query")
      state = .checking
      _ = try await store.repository.documents(filter: filterState).fetch(limit: 1)
      Logger.shared.info("Documents received, setting filter")
      outputQuery = query
      state = .valid
    } catch {
      Logger.shared.error(
        "Received error loading documents with filter, presenting error and not modifying actual filter state: \(error)"
      )
      state = .error
    }
  }

  var body: some View {
    NavigationStack {
      CustomFieldQueryEditView(query: $query) {
        if state == .error {
          HStack(alignment: .top) {
            Image(systemName: "xmark.circle.fill")
            Text(.customFields(.queryInvalidFilter))
          }
          .foregroundStyle(.red)
        }
      }
      .animation(.spring, value: state)

      .navigationBarTitleDisplayMode(.inline)
      .navigationTitle(.customFields(.title))

      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          switch state {
          case .valid:
            SaveButton(action: { dismiss() })
              .backport.glassProminentButtonStyle(or: .automatic)
          case .error:
            Button(.customFields(.filterAbandonButtonLabel), role: .destructive) {
              dismiss()
            }
            .tint(.red)
          case .checking:
            ProgressView()
          }
        }
      }
    }

    .interactiveDismissDisabled(state != .valid)

    .onChange(of: query) {
      Task {
        await validate()
      }
    }
  }
}

private let customFields = [
  CustomField(id: 1, name: "Custom float", dataType: .float),
  CustomField(id: 2, name: "Custom bool", dataType: .boolean),
  CustomField(id: 4, name: "Custom integer", dataType: .integer),
  CustomField(id: 7, name: "Custom string", dataType: .string),
  CustomField(id: 3, name: "Custom date", dataType: .date),
  CustomField(id: 6, name: "Local currency", dataType: .monetary),  // No default currency
  CustomField(
    id: 5, name: "Default USD", dataType: .monetary,
    extraData: .init(defaultCurrency: "USD")
  ),  // Default currency
  CustomField(id: 8, name: "Custom url", dataType: .url),
  CustomField(id: 9, name: "Custom doc link", dataType: .documentLink),
  CustomField(
    id: 10, name: "Custom select", dataType: .select,
    extraData: .init(selectOptions: [
      .init(id: "aa", label: "Option A"),
      .init(id: "bb", label: "Option B"),
      .init(id: "cc", label: "Option C"),
    ])
  ),
  CustomField(id: 11, name: "Unknown field", dataType: .other("plumbus")),
]

private struct PreviewHelper<C: View>: View {
  @State var store = DocumentStore.preview(TransientRepository())

  @State var show = false

  @ViewBuilder
  var content: () -> C

  func addDocuments() async {
    let documents: [(String, String)] = [
      ("Invoice #123", "file1.pdf"),
      ("Receipt for groceries", "file2.pdf"),
      ("Tax document 2024", "file3.pdf"),
      ("Invoice #456", "file4.pdf"),
      ("Meeting notes", "file5.pdf"),
    ]

    for (title, filename) in documents {
      let protoDoc = ProtoDocument(
        title: title,
        asn: nil,
        documentType: nil,
        correspondent: nil,
        tags: [],
        created: .now,
        storagePath: nil
      )
      try? await store.repository.create(
        document: protoDoc, file: URL(string: "file:///\(filename)")!, filename: filename
      )
    }
  }

  var body: some View {
    NavigationStack {
      if show {
        content()
      }
    }
    .task {
      do {
        let repository = store.previewRepository(as: TransientRepository.self)
        repository.addUser(
          User(id: 1, isSuperUser: false, username: "user", groups: [1]))
        try? repository.login(userId: 1)
        for field in customFields {
          _ = try await repository.add(customField: field)
        }
        try await store.sync()
        await addDocuments()

        show = true
      } catch {}
    }
    .environment(store)
  }
}

#Preview("Combined") {
  @Previewable @State var filterState = FilterState.default

  PreviewHelper {
    CustomFieldQueryEditView(query: $filterState.customField)
    Button("Print!") {
      print(filterState.customField.rawValue)
    }
  }
}

#Preview("FilterView") {
  @Previewable @State var filterState = FilterState.default

  PreviewHelper {
    CustomFieldFilterView(query: $filterState.customField)
  }
}

#Preview("String") {
  @Previewable @State var expr = ExprContent(id: 7, op: .exists, arg: .string("test"))

  PreviewHelper {
    ExprView(expr: $expr)
  }
}
