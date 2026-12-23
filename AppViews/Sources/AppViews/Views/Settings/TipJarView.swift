import AppShared
import StoreKit
import SwiftUI

@Observable
@MainActor
public class TipJarStore {
  public enum LoadState {
    case idle
    case loading
    case loaded([ProductID: Product])
    case failed
  }

  public struct TipJarAlert: Identifiable, Sendable {
    public let id = UUID()
    let title: LocalizedStringResource
    let message: LocalizedStringResource
  }

  public enum ProductID: String, CaseIterable {
    case tip_small, tip_medium, tip_large, tip_xlarge

    var emoji: String {
      switch self {
      case .tip_small: "☕"
      case .tip_medium: "🙌"
      case .tip_large: "🤩"
      case .tip_xlarge: "💰"
      }
    }
  }

  public private(set) var loadState: LoadState = .idle
  public var purchasingProductID: String? = nil
  public var alert: TipJarAlert? = nil

  @ObservationIgnored
  private var updatesTask: Task<Void, Never>?

  public init() {
    updatesTask = Task { await listenForTransactions() }
  }

  deinit {
    updatesTask?.cancel()
  }

  public func loadProducts() async {
    loadState = .loading
    do {
      let raw = try await Product.products(for: ProductID.allCases.map { $0.rawValue })
      var products = [ProductID: Product]()
      for product in raw {
        guard let id = ProductID(rawValue: product.id) else { continue }
        products[id] = product
      }
      loadState = .loaded(products)
    } catch {
      loadState = .failed
    }
  }

  public func purchase(_ product: Product) async {
    purchasingProductID = product.id
    defer { purchasingProductID = nil }

    do {
      let result = try await product.purchase()
      switch result {
      case .success(let verificationResult):
        let transaction = try checkVerified(verificationResult)
        await transaction.finish()
        Haptics.shared.notification(.success)
        alert = TipJarAlert(
          title: .settings(.tipJarThanksTitle),
          message: .settings(.tipJarThanksMessage))
      case .pending:
        alert = TipJarAlert(
          title: .settings(.tipJarPendingTitle),
          message: .settings(.tipJarPendingMessage))
      case .userCancelled:
        break
      @unknown default:
        break
      }
    } catch {
      alert = TipJarAlert(
        title: .settings(.tipJarPurchaseErrorTitle),
        message: .settings(.tipJarPurchaseErrorMessage))
    }
  }

  private func listenForTransactions() async {
    for await result in Transaction.updates {
      guard let transaction = try? checkVerified(result) else { continue }
      await transaction.finish()
    }
  }

  private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
    switch result {
    case .verified(let safe):
      return safe
    case .unverified:
      throw TipJarStoreError.failedVerification
    }
  }
}

public enum TipJarStoreError: Error {
  case failedVerification
}

public struct TipJarView: View {
  @Environment(\.onTint) private var onTint
  public init() {}

  @State private var store = TipJarStore()

  public var body: some View {
    Form {
      Section {
        VStack {
          HStack {
            Text("🫙")
              .font(.custom("big", size: 50, relativeTo: .title))
            Text(.settings(.tipJarTipsLabel))
              .font(.title)
              .foregroundStyle(Color.accentColor)
              .bold()
          }
          Text(.settings(.tipJarDescription))
            .font(.callout)
        }
      }

      Section(String(localized: .settings(.tipJarOptionsTitle))) {
        tipOptions
      }
    }
    .navigationTitle(Text(.settings(.tipJarTitle)))
    .navigationBarTitleDisplayMode(.inline)
    .task {
      await store.loadProducts()
    }
    .refreshable {
      await store.loadProducts()
    }

    .tipJarAlert($store.alert)
  }

  @ViewBuilder
  private var tipOptions: some View {
    switch store.loadState {
    case .idle, .loading:
      HStack {
        ProgressView(String(localized: .settings(.tipJarLoading)))
          .frame(maxWidth: .infinity, alignment: .center)
      }
    case .failed:
      Text(.settings(.tipJarLoadError))
        .foregroundStyle(.secondary)
    case .loaded(let products):
      if products.isEmpty {
        Text(.settings(.tipJarNoProducts))
          .foregroundStyle(.secondary)
      } else {
        let knownProducts = TipJarStore.ProductID.allCases.compactMap { id in
          products[id].map { (id, $0) }
        }
        ForEach(knownProducts, id: \.0) { id, product in
          tipRow(for: product, id: id)
        }
      }
    }
  }

  private func tipRow(for product: Product, id: TipJarStore.ProductID) -> some View {
    let isProcessing = store.purchasingProductID == product.id

    return Button {
      Task { await store.purchase(product) }
    } label: {
      HStack(alignment: .center, spacing: 12) {
        Text(id.emoji)
          .font(.title)
        VStack(alignment: .leading, spacing: 4) {
          Text(product.displayName)
          if !product.description.isEmpty {
            Text(product.description)
              .font(.footnote)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        //        Spacer()

        VStack {
          if isProcessing {
            ProgressView()
          } else {
            Text(product.displayPrice)
          }
        }
        .fontWeight(.semibold)
        .foregroundStyle(onTint)
        .padding(.horizontal)
        .padding(.vertical, 5)
        .background(Capsule())
      }
      .animation(.default, value: store.purchasingProductID)
    }
    .disabled(store.purchasingProductID != nil)
  }
}

/// One-tap tip buttons for embedding outside of the tip jar screen.
public struct TipJarQuickOptions: View {
  public init() {}

  @State private var store = TipJarStore()

  private var products: [(TipJarStore.ProductID, Product)] {
    guard case .loaded(let products) = store.loadState else { return [] }
    return TipJarStore.ProductID.allCases.compactMap { id in
      products[id].map { (id, $0) }
    }
  }

  public var body: some View {
    HStack(spacing: 8) {
      ForEach(products, id: \.0) { id, product in
        Button {
          Task { await store.purchase(product) }
        } label: {
          VStack(spacing: 2) {
            Text(id.emoji)
            if store.purchasingProductID == product.id {
              ProgressView()
            } else {
              Text(product.displayPrice)
                .font(.footnote)
                .fontWeight(.semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }
          }
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(store.purchasingProductID != nil)
      }
    }
    .frame(minHeight: 52)
    .task {
      await store.loadProducts()
    }
    .tipJarAlert($store.alert)
  }
}

extension View {
  fileprivate func tipJarAlert(_ alert: Binding<TipJarStore.TipJarAlert?>) -> some View {
    self.alert(
      unwrapping: alert,
      title: { alert in
        Text(alert.title)
      },
      actions: { _ in
        Button(.app(.ok)) { alert.wrappedValue = nil }
      },
      message: { alert in
        Text(alert.message)
      })
  }
}

#Preview("TipJarView") {
  NavigationStack {
    TipJarView()
  }
}
