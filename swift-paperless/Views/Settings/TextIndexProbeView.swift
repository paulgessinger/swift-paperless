//
//  TextIndexProbeView.swift
//  swift-paperless
//
//  Debug-menu screen that queries the full-text index over the stored texts.
//  Debug-only: strings are verbatim English on purpose, so they don't reach
//  translators.
//

import AppShared
import Persistence
import SwiftUI

struct TextIndexProbeView: View {
  @Environment(DocumentStore.self) private var store

  @State private var query = ""
  @State private var probe: TextIndexProbe?
  @State private var failure: String?

  var body: some View {
    List {
      if let failure {
        Text(verbatim: failure)
          .foregroundStyle(.red)
          .textSelection(.enabled)
      }
      if let probe {
        Section {
          LabeledContent {
            Text(verbatim: probe.bytes.formatted(.byteCount(style: .file)))
          } label: {
            Text(verbatim: "Index size")
          }
          LabeledContent {
            Text(verbatim: probe.awaiting.formatted())
          } label: {
            Text(verbatim: "Texts not indexed yet")
          }
        } footer: {
          Text(
            verbatim:
              "Each search term must be part of a term of the text, as on the server. All servers' index."
          )
        }
        if !query.isEmpty {
          Section {
            ForEach(probe.matches, id: \.documentID) { match in
              LabeledContent {
                Text(verbatim: "#\(match.documentID)")
              } label: {
                Text(verbatim: match.title)
              }
            }
          } header: {
            Text(
              verbatim:
                "\(probe.matches.count) documents in \(probe.duration.formatted(.units(allowed: [.milliseconds])))"
            )
          }
        }
      }
    }
    .navigationTitle(Text(verbatim: "Text index"))
    .searchable(text: $query)
    .task(id: query) {
      // Typing settles before a query runs.
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled else { return }
      do {
        probe = try await store.probeTextIndex(query)
        failure = probe == nil ? "No database: there is no active server session." : nil
      } catch {
        failure = String(describing: error)
      }
    }
  }
}
