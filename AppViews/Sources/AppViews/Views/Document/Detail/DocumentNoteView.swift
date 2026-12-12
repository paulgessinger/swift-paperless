//
//  DocumentNoteView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 27.07.2024.
//

import AppShared
import DataModel
import Networking
import SwiftUI
import os

private struct CreateNoteView: View {
  @Binding public var document: Document
  @Binding public var notes: [Document.Note]

  @State private var noteText: String = ""
  @State private var saving = false

  @FocusState private var focused: Bool

  @Environment(\.dismiss) private var dismiss
  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController

  private func saveNote() async {
    guard canSave else { return }

    let note = ProtoDocument.Note(note: noteText)
    saving = true

    do {
      try await store.addNote(to: document, note: note)
      TelemetryService.record(.notes)
      // We have no way to only get the new note here
      notes = try await store.notes(for: document)
      document.notes = NotesPayload(notes: notes)
      Haptics.shared.notification(.success)
      dismiss()
    } catch {
      Logger.shared.error("Error adding note to document: \(error)")
      errorController.push(mutationError: error)
      saving = false
    }
  }

  private enum Mode: Hashable {
    case write
    case preview
  }

  @State private var mode = Mode.write

  private var canSave: Bool {
    !noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saving
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section {
          Picker(selection: $mode) {
            Text(.documentMetadata(.noteEditorWrite)).tag(Mode.write)
            Text(.documentMetadata(.noteEditorPreview)).tag(Mode.preview)
          } label: {
            EmptyView()
          }
          .pickerStyle(.segmented)
          .listRowInsets(EdgeInsets())
          .listRowBackground(Color.clear)
        }

        Section {
          // The field stays in the layout during preview so the box keeps
          // its height when switching modes.
          ZStack(alignment: .topLeading) {
            // Return inserts a line break; the Save button saves.
            TextField(
              .documentMetadata(.notePlaceholder),
              text: $noteText,
              axis: .vertical
            )
            .lineLimit(8...)
            .focused($focused)
            .opacity(mode == .write ? 1 : 0)
            .allowsHitTesting(mode == .write)
            .accessibilityHidden(mode != .write)

            if mode == .preview {
              if noteText.isEmpty {
                Text(.documentMetadata(.notePlaceholder))
                  .foregroundStyle(.tertiary)
              } else {
                MarkdownNoteText(noteText)
              }
            }
          }
        } footer: {
          Text(.documentMetadata(.noteEditorMarkdownHint))
        }
      }

      .listSectionSpacing(.compact)
      .contentMargins(.top, 8, for: .scrollContent)

      .onChange(of: mode) {
        focused = mode == .write
      }

      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          CancelIconButton()
        }

        ToolbarItem(placement: .confirmationAction) {
          SaveButton(action: {
            Task { await saveNote() }
          })
          .disabled(!canSave)
        }
      }

      .navigationTitle(.documentMetadata(.noteCreate))
      .navigationBarTitleDisplayMode(.inline)
    }
    .task {
      focused = true
    }
  }
}

/// A note body laid out block by block from its Markdown.
private struct MarkdownNoteText: View {
  let blocks: [MarkdownBlock]

  init(_ markdown: String) {
    blocks = MarkdownBlock.parse(markdown)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(blocks.indices, id: \.self) { index in
        blockView(blocks[index])
      }
    }
  }

  @ViewBuilder
  private func blockView(_ block: MarkdownBlock) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      if let marker = block.listMarker {
        Group {
          switch marker {
          case .bullet: Text(verbatim: "•")
          case .number(let number): Text(verbatim: "\(number).").monospacedDigit()
          }
        }
        .foregroundStyle(.secondary)
      }
      content(block)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    // Paragraphs after the first in a list item line up with its text.
    .padding(.leading, CGFloat(max(block.listDepth - 1, 0)) * 16)
    .padding(.leading, block.listDepth > 0 && block.listMarker == nil ? 14 : 0)
    .padding(.leading, block.isQuoted ? 12 : 0)
    .overlay(alignment: .leading) {
      if block.isQuoted {
        RoundedRectangle(cornerRadius: 1.5)
          .fill(.tertiary)
          .frame(width: 3)
      }
    }
    .foregroundStyle(block.isQuoted ? .secondary : .primary)
  }

  @ViewBuilder
  private func content(_ block: MarkdownBlock) -> some View {
    switch block.kind {
    case .paragraph:
      Text(block.content)
    case .heading(let level):
      Text(block.content)
        .font(level <= 1 ? .title2 : level == 2 ? .title3 : .headline)
        .fontWeight(.semibold)
    case .codeBlock:
      Text(block.content)
        .font(.callout.monospaced())
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 6))
    case .thematicBreak:
      Divider()
    }
  }
}

public struct DocumentNoteView: View {
  @Binding public var document: Document

  public init(document: Binding<Document>) {
    self._document = document
  }

  @State private var notes: [Document.Note] = []

  @Environment(DocumentStore.self) private var store
  @EnvironmentObject private var errorController: ErrorController

  @Environment(\.dismiss) private var dismiss

  @State private var adding = false
  @State private var noteToDelete: Document.Note?

  @Bindable private var appSettings = AppSettings.shared

  private func delete(_ note: Document.Note) {
    Task {
      do {
        try await store.deleteNote(from: document, id: note.id)
        notes = notes.filter { $0.id != note.id }
        document.notes = NotesPayload(notes: notes)
      } catch let error where error.isCancellationError {
      } catch {
        Logger.shared.error("Error deleting note from document: \(error)")
        errorController.push(mutationError: error)
      }
    }
  }

  /// Load the document's notes. `userInitiated` controls whether a failure is
  /// surfaced: a pull-to-refresh (`true`) toasts; the on-appear `.task` (`false`)
  /// stays silent — it isn't user-initiated, and an offline open falls back to
  /// whatever the cache holds.
  private func loadNotes(userInitiated: Bool) async {
    // Offline, the cache answers this without throwing, so the notice has to
    // come from the network state at the gesture, not from a failure.
    // Remembered, so the error path doesn't say it a second time.
    let announcedOffline = userInitiated && errorController.noteOfflineIfNeeded()
    do {
      notes = try await store.notes(for: document)
    } catch let error where error.isCancellationError {} catch {
      Logger.shared.error("Error loading notes for document: \(error)")
      if userInitiated, !announcedOffline {
        errorController.push(readError: error)
      }
    }
  }

  private var canViewNotes: Bool {
    store.permissions.test(.view, for: .note)
  }

  public var body: some View {
    NavigationStack {
      VStack {
        if !canViewNotes {
          Form {
            ContentUnavailableView(
              String(localized: .permissions(.noViewPermissionsDisplayTitle)),
              systemImage: "lock.fill",
              description: Text(.permissions(.noViewPermissionsNotes)))
          }
        } else if notes.isEmpty {
          Form {
            ContentUnavailableView {
              Label(.documentMetadata(.notesEmptyTitle), systemImage: "note.text")
            } description: {
              Text(.documentMetadata(.notesEmptyDescription))
            }
          }
        } else {
          List {
            Section {
              ForEach(notes) { note in
                VStack(alignment: .leading) {
                  HStack {
                    Text(note.created.formatted(date: .numeric, time: .omitted))
                    if let user = note.user, !user.username.isEmpty {
                      Spacer()
                      Text(user.username)
                    }
                  }
                  .font(.caption)
                  if appSettings.showNotesRawText {
                    Text(note.note)
                      .font(.callout.monospaced())
                  } else {
                    MarkdownNoteText(note.note)
                  }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                .if(store.permissions.test(.delete, for: .note)) {
                  $0.swipeActions(edge: .trailing) {
                    Button(
                      .app(.delete), role: .destructive,
                      action: { delete(note) })
                  }
                }
              }
            }
          }
        }
      }
      .animation(.spring, value: document)

      .navigationBarTitleDisplayMode(.inline)
      .navigationTitle(.documentMetadata(.notes))

      .scrollBounceBehavior(.basedOnSize)

      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          CancelIconButton()
        }

        if canViewNotes {
          ToolbarItem(placement: .topBarTrailing) {
            Toggle(isOn: $appSettings.showNotesRawText) {
              Label(
                .documentMetadata(.notesShowRawText),
                systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .toggleStyle(.button)
          }

          ToolbarItem(placement: .topBarTrailing) {
            Button {
              adding = true
            } label: {
              Label(.app(.add), systemImage: "plus")
            }
            .disabled(!store.permissions.test(.add, for: .note))
          }
        }
      }

      .refreshable {
        await loadNotes(userInitiated: true)
      }

      .sheet(isPresented: $adding) {
        CreateNoteView(document: $document, notes: $notes)
      }
    }

    .task {
      guard canViewNotes else { return }
      await loadNotes(userInitiated: false)
    }
  }
}

// - MARK: Preview

private struct PreviewHelper: View {
  @State public var store = DocumentStore.preview(PreviewRepository(downloadDelay: 3.0))
  @StateObject public var errorController = ErrorController()

  @State public var document: Document?
  @State public var metadata: Metadata?

  public var body: some View {
    NavigationStack {
      VStack {
        if document != nil {
          DocumentNoteView(document: Binding($document)!)
        }
      }
      .task {
        document = try? await store.document(id: 1)
        if let document {
          metadata = try? await store.repository.metadata(documentId: document.id)
        }
      }
    }
    .environment(store)
    .environmentObject(errorController)

    .task {
      try? await store.sync()
    }
  }
}

#Preview {
  PreviewHelper()
}
