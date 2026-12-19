//
//  ImportActivityRow.swift
//  AppViews
//

import AppShared
import Persistence
import SwiftUI

extension ImportActivityItem {
  /// The symbol and its colour for the item's state.
  public var symbol: (name: String, color: Color) {
    switch attention {
    case .signIn: return ("person.crop.circle.badge.exclamationmark", .orange)
    case .failed: return ("exclamationmark.circle.fill", .red)
    case .rejected: return ("xmark.circle.fill", .red)
    case .duplicate: return ("doc.on.doc.fill", .red)
    case .unconfirmed: return ("questionmark.circle.fill", .orange)
    case nil: break
    }
    switch pending.record.state {
    case .uploading: return ("arrow.up.circle.fill", .accentColor)
    case .queued: return ("clock", .secondary)
    case .draft:
      return (
        pending.isImagesOnly ? "photo.on.rectangle" : "doc.badge.ellipsis", .secondary
      )
    case .accepted: return ("gearshape.2.fill", .blue)
    case .consumed: return ("checkmark.circle.fill", .green)
    case .failed: return ("exclamationmark.circle.fill", .red)
    case .rejected: return ("xmark.circle.fill", .red)
    }
  }

  /// The share of the upload sent so far, while this process uploads it.
  public var uploadFraction: Double? {
    guard let progress, progress.totalBytes > 0 else { return nil }
    return min(1, Double(progress.sentBytes) / Double(progress.totalBytes))
  }
}

/// One pending import: symbol, title, status line, and a
/// progress bar while it uploads.
public struct ImportActivityRow<Accessory: View>: View {
  let item: ImportActivityItem
  let subtitle: String?
  let accessory: Accessory

  @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 26

  /// - Parameter subtitle: replaces the item's status line.
  public init(
    item: ImportActivityItem, subtitle: String? = nil,
    @ViewBuilder accessory: () -> Accessory = { EmptyView() }
  ) {
    self.item = item
    self.subtitle = subtitle
    self.accessory = accessory()
  }

  public var body: some View {
    HStack(spacing: 12) {
      let symbol = item.symbol
      Image(systemName: symbol.name)
        .font(.title3)
        .foregroundStyle(symbol.color)
        .frame(width: symbolWidth)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 3) {
        Text(ImportStatusText.title(of: item))
          .fontWeight(.semibold)
          .lineLimit(2)
        Text(subtitle ?? ImportStatusText.subtitle(of: item))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(2)
        // Last, so that the text stays in place when the bar goes.
        if let fraction = item.uploadFraction {
          ProgressView(value: fraction)
            .tint(.accentColor)
            .padding(.top, 5)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      accessory
    }
    .accessibilityElement(children: .combine)
  }
}

/// Drafts added together, as one row: how many, and where they came from.
public struct ImportDraftGroupRow: View {
  let group: ImportDraftGroup

  @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 26

  public init(group: ImportDraftGroup) {
    self.group = group
  }

  private var isImagesOnly: Bool {
    group.items.allSatisfy(\.pending.isImagesOnly)
  }

  public var body: some View {
    HStack(spacing: 12) {
      Image(systemName: isImagesOnly ? "photo.on.rectangle" : "doc.on.doc")
        .font(.title3)
        .foregroundStyle(.secondary)
        .frame(width: symbolWidth)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 3) {
        Text(
          isImagesOnly
            ? .imports(.photosCount(group.items.reduce(0) { $0 + $1.pending.files.count }))
            : .imports(.documentsCount(group.items.count))
        )
        .fontWeight(.semibold)
        Text(ImportStatusText.subtitle(of: group.items[0]))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .combine)
  }
}
