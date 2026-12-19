//
//  TaskDetailView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 03.05.2024.
//

import AppShared
import AppViews
import DataModel
import Networking
import Nuke
import SwiftUI
import os

extension TaskStatus {
  var icon: String {
    switch self {
    case .PENDING:
      "clock"
    case .STARTED:
      "clock.badge.checkmark"
    case .SUCCESS:
      "checkmark.circle"
    case .FAILURE:
      "xmark.circle"
    case .RETRY:
      "clock.arrow.circlepath"
    case .REVOKED:
      "clock.badge.xmark"
    case .UNKNOWN:
      "questionmark.circle"
    }
  }

  var label: some View {
    let image: String
    let color: Color
    switch self {
    case .PENDING:
      image = "clock"
      color = .primary
    case .STARTED:
      image = "clock.badge.checkmark"
      color = .primary
    case .SUCCESS:
      image = "checkmark.circle"
      color = .green
    case .FAILURE:
      image = "x.circle"
      color = .red
    case .RETRY:
      image = "clock.arrow.circlepath"
      color = .yellow
    case .REVOKED:
      image = "clock.badge.xmark"
      color = .yellow
    case .UNKNOWN:
      image = "questionmark.circle"
      color = .secondary
    }

    return Label(
      "\(self)".capitalized,
      systemImage: image
    )
    .foregroundColor(color)
  }
}

struct TaskDetailView: View {
  let task: PaperlessTask

  @Environment(DocumentStore.self) private var store

  private enum DocumentResult {
    case document(_: Document)
    case missing(_: UInt)
  }

  @State private var document: DocumentResult?

  private var title: String {
    String(localized: .tasks(.task(String(task.id))))
  }

  private var fmt: DateFormatter {
    let fmt = DateFormatter()
    fmt.dateStyle = .short
    fmt.timeStyle = .short
    return fmt
  }

  var body: some View {
    ScrollView(.vertical) {
      VStack(alignment: .leading) {
        VStack(alignment: .leading) {
          Text(task.taskFileName ?? String(localized: .tasks(.unknownFileName)))
            .font(.headline)

          Divider()

          HStack {
            Text(.tasks(.idLabel))
              .foregroundStyle(.secondary)
            Text(String(task.id))
              .frame(maxWidth: .infinity, alignment: .trailing)
          }

          Divider()

          if let created = task.dateCreated {
            HStack {
              Text(.tasks(.createdLabel))
                .foregroundStyle(.secondary)
              Spacer()
              Text("\(fmt.string(from: created))")
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            Divider()
          }

          HStack {
            Text(.tasks(.status))
              .foregroundStyle(.secondary)
            Spacer()
            task.status.label
              .labelStyle(.iconOnly)
            Text(task.status.name)
          }

          if let result = task.localizedResult {
            Divider()
            VStack(alignment: .leading) {
              Text(.tasks(.result))
                .foregroundStyle(.secondary)
              Text(result)
                .italic()
            }
          }
        }
        .padding()
        //                .background(Color.systemBackground)
        .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 25, style: .continuous)
            .stroke(.tertiary)
        )
        .padding()

        if let document {
          switch document {
          case .document(let document):
            VStack {
              Text(.tasks(.relatedDocument))
                .font(.headline)
                .padding(.top, 30)
                .frame(maxWidth: .infinity, alignment: .center)

              HStack {
                DocumentCell(document: document, store: store)
                Label(localized: .app(.more), systemImage: "chevron.right")
                  .labelStyle(.iconOnly)
                  .foregroundColor(.gray)
                  .font(.callout)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal)
              .padding(.vertical, 15)
              .overlay {
                NavigationLink(value: NavigationState.detail(document: document)) {
                  Color.clear
                }
              }

              .overlay(
                RoundedRectangle(cornerRadius: 25, style: .continuous)
                  .stroke(.tertiary))
            }
            .padding()

          case .missing(let id):
            Text(.tasks(.missingDocument(String(id))))
              .padding()
              .italic()
              .multilineTextAlignment(.center)
          }
        }
      }
    }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
    .scrollBounceBehavior(.basedOnSize)

    .task {
      guard let id = task.relatedDocument, let id = UInt(id) else {
        Logger.shared.error("Invalid task id: \(task.relatedDocument ?? "nil", privacy: .public)")
        return
      }
      do {
        if let document = try await store.document(id: id) {
          store.preloadThumbnail(for: document)
          withAnimation {
            self.document = .document(document)
          }
        } else {
          withAnimation {
            document = .missing(id)
          }
        }
      } catch {
        Logger.shared.error(
          "Unable to get document for related document ID \(id, privacy: .public): \(error)")
        withAnimation {
          document = .missing(id)
        }
      }
    }
  }
}

// MARK: - Previews

private struct PreviewHelperView<Content: View>: View {
  @State private var store = DocumentStore.preview()

  @ViewBuilder var content: () -> Content

  var body: some View {
    content()
      .environment(store)
  }
}

#Preview("Task") {
  let task = PaperlessTask(
    id: 2748,
    taskId: UUID(uuidString: "ef16d8fb-c495-4850-92b8-73a64109674e")!,
    taskFileName: "2021-05-04--Letter_Vorläufiger Bescheid Promotion__DOCT.pdf",
    dateCreated: Calendar.current.date(
      from: DateComponents(year: 2023, month: 12, day: 4, hour: 9, minute: 10, second: 24))!,
    dateDone: Calendar.current.date(
      from: DateComponents(year: 2023, month: 12, day: 4, hour: 9, minute: 10, second: 24))!,
    type: "file",
    status: .SUCCESS,
    result: "Success. New document id 2232 created",
    acknowledged: false,
    relatedDocument: "22"
  )

  return PreviewHelperView {
    NavigationStack {
      TaskDetailView(task: task)
    }
  }
}
