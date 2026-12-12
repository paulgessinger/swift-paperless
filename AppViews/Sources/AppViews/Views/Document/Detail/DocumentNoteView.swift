//
//  DocumentNoteView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 27.07.2024.
//

import AppShared
import DataModel
import MarkdownUI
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

    let note = ProtoDocument.Note(note: noteText, format: supportsMarkdown ? .markdown : .plain)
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

  /// Older servers store every note as plain text, so the editor offers no
  /// Markdown preview or hint there.
  private var supportsMarkdown: Bool {
    store.repository.supports(feature: .markdownNotes)
  }

  private var canSave: Bool {
    !noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saving
  }

  public var body: some View {
    NavigationStack {
      Form {
        if supportsMarkdown {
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
          if supportsMarkdown {
            Text(.documentMetadata(.noteEditorMarkdownHint))
          }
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

/// A Markdown note body, rendered close to how the web interface shows it.
private struct MarkdownNoteText: View {
  let markdown: String

  init(_ markdown: String) {
    self.markdown = markdown
  }

  var body: some View {
    Markdown(markdown)
      // The web interface keeps single line breaks.
      .markdownSoftBreakMode(.lineBreak)
      .markdownImageProvider(NoteImagePlaceholder())
      .markdownInlineImageProvider(NoteInlineImagePlaceholder())
  }
}

/// Shows a photo symbol and the image's file name instead of loading it, so
/// opening a note never fetches remote URLs. The web interface doesn't load
/// note images either.
private struct NoteImagePlaceholder: ImageProvider {
  func makeImage(url: URL?) -> some View {
    Label {
      Text(verbatim: Self.name(of: url))
    } icon: {
      Image(systemName: "photo")
    }
    .font(.callout)
    .foregroundStyle(.secondary)
  }

  private static func name(of url: URL?) -> String {
    guard let url else { return "" }
    let file = url.lastPathComponent
    return file.isEmpty || file == "/" ? url.host() ?? url.absoluteString : file
  }
}

/// Shows a photo symbol for an image inside a line of text, without loading it.
private struct NoteInlineImagePlaceholder: InlineImageProvider {
  func image(with url: URL, label: String) async throws -> Image {
    let symbol = Image(systemName: "photo")
    guard !label.isEmpty else { return symbol }
    // A symbol image takes no accessibility label, so VoiceOver would only
    // say "photo". Drawing it into a labelled image keeps the alt text.
    let size = CGSize(width: 20, height: 16)
    return Image(size: size, label: Text(verbatim: label)) { context in
      context.draw(symbol, in: CGRect(origin: .zero, size: size))
    }
    .renderingMode(.template)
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
                  switch (note.format, appSettings.showNotesRawText) {
                  case (.markdown, false):
                    MarkdownNoteText(note.note)
                  case (.markdown, true):
                    Text(note.note)
                      .font(.callout.monospaced())
                  case (.plain, _):
                    Text(note.note)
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
          // Plain notes look the same either way.
          if notes.contains(where: { $0.format == .markdown }) {
            ToolbarItem(placement: .topBarTrailing) {
              Toggle(isOn: $appSettings.showNotesRawText) {
                Label(
                  .documentMetadata(.notesShowRawText),
                  systemImage: "chevron.left.forwardslash.chevron.right")
              }
              .toggleStyle(.button)
            }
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
