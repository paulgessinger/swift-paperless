//
//  DocumentLinkView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 15.06.25.
//

import AppShared
import Common
import DataModel
import Networking
import SwiftUI
import os

private struct SearchView: View {
  @Binding public var documentIds: [UInt]
  @Binding public var documents: [UInt: Document]
  public let document: Document?

  @Environment(DocumentStore.self) private var store
  @State private var searchText = ""
  @State private var matchingDocuments: [Document] = []

  @State private var searching: Bool = false

  public var body: some View {
    List {
      if !documentIds.isEmpty {
        Section(.customFields(.documentLinkSelectedLabel)) {
          ForEach(documentIds, id: \.self) { id in
            Button {
              documentIds.removeAll { $0 == id }
            } label: {
              HStack {
                Text(documents.title(id))
                  .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "checkmark.circle.fill")
                  .contentTransition(.symbolEffect)
              }
            }
          }
        }
      }

      Section {
        let show = matchingDocuments.filter {
          !documentIds.contains($0.id) && document?.id != $0.id
        }
        ForEach(show) { document in
          Button {
            documents[document.id] = document
            documentIds.append(document.id)
          } label: {
            HStack {
              Text(document.title)
                .frame(maxWidth: .infinity, alignment: .leading)
              Image(systemName: "plus.circle")
                .contentTransition(.symbolEffect)
            }
          }
        }
      }

      if !searching {
        Button {
          searching = true
        } label: {
          Label(localized: .customFields(.searchDocumentsButtonLabel), systemImage: "plus")
            .frame(maxWidth: .infinity, alignment: .center)
        }
      }
    }
    .animation(.spring, value: matchingDocuments)
    .animation(.spring, value: documentIds)
    .animation(.spring, value: searching)
    .searchable(
      text: $searchText,
      isPresented: $searching,
      placement: .navigationBarDrawer(displayMode: .always),
      prompt: .customFields(.documentLinkSearchPlaceholder),
    )

    .task(id: searchText) {
      guard searchText.count >= 3 else {
        matchingDocuments = []
        return
      }

      do {
        try await Task.sleep(for: .seconds(0.3))
        matchingDocuments = try await store.repository.documents(containsTitle: searchText)
      } catch  where error.isCancellationError {
        // Superseded by a newer search
      } catch {
        Logger.shared.error("Error searching documents: \(error, privacy: .public)")
      }
    }
  }
}

extension [UInt: Document] {
  /// The document's title, or its ID if it isn't loaded or can't be.
  fileprivate func title(_ id: UInt) -> String {
    self[id]?.title ?? "#\(id)"
  }
}

public struct DocumentSelectionView: View {
  public let title: String
  @Binding public var documentIds: [UInt]
  public let document: Document?

  public init(title: String, documentIds: Binding<[UInt]>, document: Document?) {
    self.title = title
    self._documentIds = documentIds
    self.document = document
  }

  @Environment(DocumentStore.self) private var store
  @Environment(\.colorScheme) private var colorScheme

  // Only for display: what is linked is decided by the IDs alone, so a document
  // that can't be loaded stays linked.
  @State private var documents: [UInt: Document] = [:]

  private let backgroundColor: Color = .accentColor
  private let foregroundColor: Color = .white

  private func loadDocuments() async {
    for id in documentIds where documents[id] == nil {
      do {
        documents[id] = try await store.repository.document(id: id)
      } catch {
        Logger.shared.error("Error loading document with ID \(id): \(error, privacy: .public)")
      }
    }
  }

  public var body: some View {
    NavigationLink {
      SearchView(documentIds: $documentIds, documents: $documents, document: document)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(title)
    } label: {
      HStack {
        VStack(alignment: .leading) {
          Text(title)
            .font(.footnote)
            .bold()

          HFlow {
            ForEach(documentIds, id: \.self) { id in
              HStack {
                Image(systemName: "doc.text")

                Text(documents.title(id))
              }
              .lineLimit(1)
              .padding(5)
              .padding(.horizontal, 10)
              .foregroundStyle(foregroundColor)
              .background {
                RoundedRectangle(cornerRadius: 5)
                  .fill(backgroundColor)
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }

        if documentIds.isEmpty {
          Text(.customFields(.documentLinkEmptyLabel))
        }
      }
    }

    .task(id: documentIds) {
      await loadDocuments()
    }
  }
}

public struct DocumentLinkView: View {
  @Binding public var instance: CustomFieldInstance
  public let document: Document?

  public var body: some View {
    DocumentSelectionView(
      title: instance.field.name,
      documentIds: $instance.value.documentLink,
      document: document)
  }
}

private let field = CustomField(id: 9, name: "Custom doc link", dataType: .documentLink)

#Preview {
  @Previewable @State var instance = CustomFieldInstance(field: field, value: .documentLink([2]))
  @Previewable
  @State var store = DocumentStore.preview(TransientRepository())
  @Previewable @State var document: Document? = nil

  NavigationStack {
    Form {
      if let document {
        DocumentLinkView(instance: $instance, document: document)
      }

      Section("Instance") {
        Text(String(describing: instance.value))
      }
    }
  }
  .environment(store)
  .task {
    let documents = [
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

    if let allDocuments = try? store.repository.documents(filter: .default),
      let doc = try? await allDocuments.fetch(limit: 10000).first
    {
      document = doc
    }
  }
}
