import ComposableArchitecture
import HermesKit
import SwiftUI

/// Keeps optional reviews separate from chat messages and blocking approvals.
/// Reads never retarget a draft, and a reply to an old request cannot change
/// another chat or undo a save.
@MainActor @Observable
final class ClassificationForm {
  private(set) var session: ClassificationSession?
  private(set) var reviews: [ClassificationReview] = []
  private(set) var draft: ClassificationDraft?
  private(set) var saving = false
  private(set) var issue: String?
  private var request = UUID()

  var suggested: ClassificationReview? {
    reviews.first { $0.prediction.choice == nil } ?? reviews.first
  }

  func open(_ review: ClassificationReview) {
    guard !saving, reviews.contains(review) else { return }
    draft = ClassificationDraft(review)
    issue = nil
  }

  func select(_ choice: ClassificationChoice) {
    guard !saving, issue == nil else { return }
    draft?.selection = choice
  }

  func close() {
    draft = nil
    issue = nil
    saving = false
  }

  /// A missing plugin needs no more requests until a new turn or reconnect.
  /// On a changed or deleted review, require a fresh choice before another save.
  @discardableResult
  func refresh(_ target: ClassificationSession?, using client: ClassificationReviewClient) async -> Bool {
    if session != target {
      session = target
      request = UUID()
      close()
      reviews = []
    }
    guard let target, !saving else { return true }
    let read = UUID()
    request = read
    do {
      let rows = try await client.list(target)
      guard !Task.isCancelled, request == read else { return true }
      if rows != reviews { reviews = rows }
      if let draft, !rows.contains(draft.review), issue == nil {
        issue = "Review changed"
      }
    } catch {
      guard !Task.isCancelled, request == read else { return true }
      reviews = []
      if draft != nil, issue == nil { issue = "Review unavailable" }
      return error as? RESTError != .notFound
    }
    return true
  }

  /// Mark the button busy immediately on tap. SwiftUI runs the write as a
  /// task tied to this presentation. A lost reply never triggers a retry.
  func submit() {
    guard let draft, reviews.contains(draft.review), issue == nil, !saving else { return }
    request = UUID()
    saving = true
  }

  func save(using client: ClassificationReviewClient) async {
    guard saving, let draft, let session else { return }
    let write = request
    do {
      let row = try await client.save(session, draft)
      guard request == write else { return }
      if let index = reviews.firstIndex(of: draft.review) { reviews[index] = row }
      close()
    } catch {
      guard request == write else { return }
      if case RESTError.server(status: 409, detail: _) = error {
        issue = "Review changed"
      } else {
        issue = "Save unconfirmed"
      }
      reviews = []
      // Keep the save task alive until the reread finishes. The sheet cancels
      // that task when the spinner goes away.
      let latest = try? await client.list(session)
      guard request == write else { return }
      reviews = latest ?? []
      saving = false
    }
  }
}

/// The toolbar remains usable throughout streaming. Only a deliberate tap opens
/// a sheet. Switching profiles or chats drops the old sheet and its draft.
struct ClassificationReviewButton: View {
  let store: StoreOf<ChatFeature>
  @Dependency(ClassificationReviewClient.self) private var client
  @Environment(\.scenePhase) private var phase
  @State private var form = ClassificationForm()

  /// Refresh immediately on submit and completion, even for a short follow-up
  /// that starts and finishes between two background reads.
  private struct Watch: Equatable {
    let session: ClassificationSession?
    let sending: Bool
    let active: Bool
  }

  var body: some View {
    let session = store.classificationSession
    let watch = Watch(session: session, sending: store.isSending, active: phase == .active)
    HStack {
      if let session, session == form.session, let review = form.suggested {
        let pending = review.prediction.choice == nil
        Button {
          form.open(review)
        } label: {
          Label(pending ? "Review #\(review.number)" : "Reviews", systemImage: "tag")
            .labelStyle(.titleAndIcon)
        }
        .accessibilityValue(review.prediction.label.title)
      }
      ChatMenuButton(store: store)
    }
    .task(id: watch) {
      guard watch.active else { return }
      while !Task.isCancelled {
        let available = await form.refresh(watch.session, using: client)
        guard watch.session != nil, available else { return }
        do {
          try await Task.sleep(for: .seconds(watch.sending || form.draft != nil ? 4 : 12))
        } catch { return }
      }
    }
    .sheet(isPresented: Binding(
      get: { session != nil && session == form.session && form.draft != nil },
      set: { if !$0 { form.close() } }
    )) {
      ClassificationSheet(form: form)
        .interactiveDismissDisabled(form.saving)
        .task(id: form.saving) {
          if form.saving { await form.save(using: client) }
        }
    }
  }
}

/// Radio buttons change only the local selection. The model pick and five
/// estimates stay visible on edits. Other and Skip have no model confidence.
struct ClassificationSheet: View {
  let form: ClassificationForm

  var body: some View {
    NavigationStack {
      if let draft = form.draft {
        Group {
          if let issue = form.issue {
            ContentUnavailableView {
              Label(issue, systemImage: "arrow.clockwise")
            } actions: {
              if let row = form.reviews.first(where: { $0.id == draft.review.id }) {
                Button("Reload") { form.open(row) }
              }
            }
          } else {
            List {
              Menu {
                ForEach(form.reviews) { row in
                  Button("Prompt #\(row.number) · \(row.prediction.label.title)") { form.open(row) }
                }
              } label: {
                Label("Prompt #\(draft.review.number)", systemImage: "chevron.up.chevron.down")
              }
              .disabled(form.reviews.count < 2)
              Section {
                ForEach(ClassificationChoice.allCases, id: \.self) { choice in
                  option(choice, in: draft)
                }
              } header: {
                Text(PromptClassification.question)
                  .font(.headline)
                  .foregroundStyle(.primary)
                  .textCase(nil)
              }
            }
            .disabled(form.saving)
          }
        }
        .navigationTitle(draft.review.prediction.choice == nil ? "Classification" : "Edit classification")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { form.close() }.disabled(form.saving)
          }
          ToolbarItem(placement: .confirmationAction) {
            if form.saving {
              ProgressView()
            } else if form.issue == nil {
              Button("Save") { form.submit() }
            }
          }
        }
      }
    }
  }

  private func option(_ choice: ClassificationChoice, in draft: ClassificationDraft) -> some View {
    let prediction = draft.review.prediction
    let selected = draft.selection == choice
    return Button {
      form.select(choice)
    } label: {
      HStack {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(selected ? Color.accentColor : Color.secondary)
          .accessibilityHidden(true)
        VStack(alignment: .leading) {
          Text(choice.title).foregroundStyle(.primary)
          if choice == prediction.label {
            Text("Model pick").font(.caption.weight(.semibold)).foregroundStyle(.tint)
          }
        }
        Spacer()
        if let score = prediction.scores[choice.rawValue] {
          Text(score, format: .percent.precision(.fractionLength(1)))
            .monospacedDigit().foregroundStyle(.secondary)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
