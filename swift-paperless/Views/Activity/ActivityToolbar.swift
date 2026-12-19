//
//  ActivityToolbar.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 03.05.2024.
//

import AppShared
import AppViews
import Persistence
import SwiftUI
import os

/// The Activity button of the document list: a badge for imports that failed
/// or finished since Activity was last opened, and a menu of what is going on.
struct TaskActivityToolbar: View {
  @Binding var navState: NavigationState?

  @Environment(DocumentStore.self) private var store
  @Environment(ImportActivityModel.self) private var activity: ImportActivityModel?

  static let numItems = 5

  private var snapshot: ImportActivitySnapshot {
    if let activity { return activity.snapshot }
    guard let serverID = store.activeServerID else { return ImportActivitySnapshot() }
    return ImportActivitySnapshot(imports: [], tasks: [serverID: store.tasks])
  }

  /// What is in flight first, then what needs the user, then what finished.
  private var menuItems: [ImportActivityItem] {
    let sections: [ImportActivitySnapshot.Section] = [
      .uploading, .needsAttention, .processing, .recent,
    ]
    return Array(sections.flatMap { snapshot[$0] }.prefix(Self.numItems))
  }

  private func status(_ item: ImportActivityItem) -> String {
    if let fraction = item.uploadFraction {
      return String(localized: .imports(.statusUploadingPercent(Int(fraction * 100))))
    }
    switch item.attention {
    case .failed: return String(localized: .imports(.statusUploadFailed))
    case .some, nil: break
    }
    if item.pending?.record.state == .accepted {
      return String(localized: .imports(.sectionProcessing))
    }
    return ImportStatusText.subtitle(of: item)
  }

  private func open(_ item: ImportActivityItem) {
    switch item.id {
    case .pendingImport(let id): navState = .importDetail(id)
    case .serverTask: navState = item.task.map { .task($0) } ?? .tasks
    }
  }

  private var showAll: LocalizedStringResource {
    let drafts = snapshot[.drafts].count
    return drafts > 0 ? .imports(.menuShowAllDrafts(drafts)) : .imports(.menuShowAll)
  }

  private var menu: some View {
    Menu {
      ForEach(menuItems) { item in
        Button {
          open(item)
        } label: {
          Label {
            Text(ImportStatusText.title(of: item))
            Text(status(item))
          } icon: {
            Image(systemName: item.symbol.name)
          }
        }
      }

      Divider()

      Button(String(localized: showAll)) {
        navState = .tasks
      }
    } label: {
      Label(localized: .imports(.activityTitle), systemImage: "checklist")
    }
    .tint(.accent)
  }

  var body: some View {
    let badge = snapshot.badgeCount
    Group {
      if #available(iOS 26.0, *) {
        // The bar clips what an item draws outside itself, and draws this.
        menu.badge(badge)
      } else {
        menu.overlay(alignment: .topTrailing) {
          if badge > 0 {
            Text(badge, format: .number)
              .font(.caption2.weight(.bold))
              .monospacedDigit()
              .foregroundStyle(.white)
              .padding(.horizontal, 5)
              .frame(minWidth: 17, minHeight: 17)
              .background(Capsule().fill(.red))
              .offset(x: 9, y: -8)
              .transition(.scale.combined(with: .opacity))
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
        }
        .animation(.default, value: badge)
      }
    }
    .accessibilityLabel(Text(.imports(.activityTitle)))
    .accessibilityValue(
      badge > 0 ? Text(.imports(.badgeAccessibility(badge))) : Text(verbatim: ""))
  }
}
