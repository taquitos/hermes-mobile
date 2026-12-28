import ComposableArchitecture
@testable import HermesKit
@testable import HermesMobile
import SwiftUI
import XCTest

/// These fixtures drive the same read, selection and save methods as the toolbar.
@MainActor
final class ClassificationFormTests: XCTestCase {
  private func host(_ view: some View) throws -> UIWindow {
    AccessibilityTree.activate()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let controller = UIHostingController(rootView: view)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    return window
  }

  /// Toolbar actions can be exposed twice, once by UIKit and again by the
  /// SwiftUI button. Activate the first matching control that accepts the tap.
  private func tap(_ title: String, in window: UIWindow) {
    let controls = AccessibilityTree.objects(in: window).filter { $0.accessibilityLabel == title }
    for item in controls where item.accessibilityActivate() { return }
    for case let button as UIControl in controls where button.isEnabled {
      button.sendActions(for: .touchUpInside)
      return
    }
    XCTFail("No active \(title) in \(controls.map { String(describing: type(of: $0)) })")
  }

  private func session(_ name: String) throws -> ClassificationSession {
    try XCTUnwrap(ClassificationSession(ChatFeature.State(
      connection: ServerConnection(baseURL: URL(string: "https://example.invalid")!, token: "test"),
      resumeStoredID: "chat", profileName: name
    )))
  }

  private func review(_ number: Int, saved: Bool = false) throws -> ClassificationReview {
    let json = """
    {"name":"review_prompt_classification","question":"\(PromptClassification.question)",
     "turn":"\(String(repeating: String(number), count: 64))","number":\(number),
     "scores":{"coding":0.4,"other":0.25,"general":0.15,"defensive_security":0.1,"unclear":0.1},
     "label":"other","revision":\(saved ? 1 : 0),"choice":\(saved ? "\"outside\"" : "null")}
    """
    return try JSONDecoder().decode(ClassificationReview.self, from: Data(json.utf8))
  }

  func testToolbarOpensAndSavesWhileAChatIsStreaming() async throws {
    let target = try session("first")
    var state = ChatFeature.State(
      connection: target.connection, resumeStoredID: target.session,
      profileName: target.profile, composerText: "Unsent draft", status: .ready
    )
    state.isSending = true
    let store = Store(initialState: state) { ChatFeature() }
    let card = try review(1)
    let receipt = try review(1, saved: true)
    let saves = LockIsolated<[ClassificationDraft]>([])
    let button = withDependencies {
      $0[ClassificationReviewClient.self] = .init(
        list: { scope in
          XCTAssertEqual(scope, target)
          return [saves.value.isEmpty ? card : receipt]
        },
        save: { scope, draft in
          XCTAssertEqual(scope, target)
          saves.withValue { $0.append(draft) }
          return receipt
        }
      )
    } operation: {
      ClassificationReviewButton(store: store)
    }
    let window = try host(NavigationStack {
      Text("Chat").toolbar { ToolbarItem(placement: .topBarTrailing) { button } }
    }.environment(\.scenePhase, .active))
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    try await Task.sleep(for: .milliseconds(400))
    tap("Review #1", in: window)
    try await Task.sleep(for: .milliseconds(600))
    let other = try XCTUnwrap(AccessibilityTree.element(labeled: "Other", in: window))
    XCTAssertTrue(other.accessibilityActivate())
    XCTAssertTrue(saves.value.isEmpty)
    tap("Save", in: window)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(saves.value.map(\.selection), [.outside])
    XCTAssertNotNil(AccessibilityTree.element(labeled: "Reviews", in: window))
    XCTAssertTrue(store.isSending)
    XCTAssertEqual(store.composerText, "Unsent draft")
    XCTAssertTrue(store.transcript.isEmpty)
    XCTAssertNil(store.pendingInteraction)
  }

  func testNativeSheetOffersTheScoredChoicesAndOnlySaveCommits() async throws {
    let card = try review(1)
    let form = ClassificationForm()
    await form.refresh(try session("first"), using: .init(
      list: { _ in [card] }, save: { _, _ in throw RESTError.notFound }
    ))
    form.open(card)
    let window = try host(ClassificationSheet(form: form))
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    try await Task.sleep(for: .milliseconds(250))
    let elements = AccessibilityTree.objects(in: window)
    let labels = elements.compactMap(\.accessibilityLabel).joined(separator: " ")
    XCTAssertTrue(labels.contains(PromptClassification.question), labels)
    for text in ["Coding and debugging", "Specialist topic", "Model pick", "Everyday tasks",
                 "Security and privacy", "Unclear or mixed", "Other", "Skip"] {
      XCTAssertTrue(labels.contains(text), labels)
    }
    let pick = try XCTUnwrap(elements.first { $0.accessibilityLabel?.contains("Specialist topic") == true })
    XCTAssertTrue(pick.accessibilityTraits.contains(.selected))
    let other = try XCTUnwrap(AccessibilityTree.element(labeled: "Other", in: window))
    XCTAssertTrue(other.accessibilityActivate())
    XCTAssertEqual(form.draft?.selection, .outside)
    XCTAssertFalse(form.saving)
    tap("Cancel", in: window)
    XCTAssertNil(form.draft)
    XCTAssertFalse(form.saving)
    form.open(card)
    try await Task.sleep(for: .milliseconds(100))
    tap("Save", in: window)
    XCTAssertTrue(form.saving)
    XCTAssertEqual(form.draft?.selection, .other)
  }

  func testReviewSelectionStaysOnDisplayedPromptAndCancelDoesNotSave() async throws {
    let first = try review(1)
    let second = try review(2)
    let scope = try session("first")
    let form = ClassificationForm()
    await form.refresh(scope, using: .init(list: { _ in [first] }, save: { _, _ in throw RESTError.notFound }))
    form.open(first)
    XCTAssertEqual(form.draft?.selection, .other)
    form.select(.general)
    await form.refresh(scope, using: .init(list: { _ in [second, first] }, save: { _, _ in throw RESTError.notFound }))
    XCTAssertEqual(form.suggested?.number, 2)
    XCTAssertEqual(form.draft?.review.number, 1)
    XCTAssertEqual(form.draft?.selection, .general)
    form.close()
    XCTAssertNil(form.draft)
    form.open(first)
    XCTAssertEqual(form.draft?.selection, .other)
    XCTAssertNil(form.reviews.last?.prediction.choice)
    form.open(second)
    form.select(.outside)
    form.submit()
    form.select(.coding)
    let receipt = try review(2, saved: true)
    await form.save(using: .init(list: { _ in [] }, save: { target, draft in
      XCTAssertEqual(target, scope)
      XCTAssertEqual(draft.review, second)
      XCTAssertEqual(draft.selection, .outside)
      return receipt
    }))
    XCTAssertNil(form.draft)
    XCTAssertEqual(form.suggested?.number, 1)
    form.open(receipt)
    XCTAssertEqual(form.draft?.selection, .outside)
    XCTAssertEqual(form.draft?.review.prediction.label, .other)
  }

  func testChangedOrDeletedReviewsRequireAnExplicitReload() async throws {
    let card = try review(1)
    let newer = try review(1, saved: true)
    let scope = try session("first")
    let form = ClassificationForm()
    await form.refresh(scope, using: .init(list: { _ in [card] }, save: { _, _ in throw RESTError.notFound }))
    form.open(card)
    form.select(.skip)
    form.submit()
    await form.save(using: .init(list: { _ in [newer] }, save: { _, draft in
      XCTAssertEqual(draft.selection, .skip)
      throw RESTError.server(status: 409)
    }))
    XCTAssertEqual(form.issue, "Review changed")
    form.submit()
    XCTAssertFalse(form.saving)
    form.open(newer)
    XCTAssertNil(form.issue)
    XCTAssertEqual(form.draft?.selection, .outside)
    await form.refresh(scope, using: .init(list: { _ in [] }, save: { _, _ in throw RESTError.notFound }))
    form.submit()
    XCTAssertFalse(form.saving)
    XCTAssertNil(form.suggested)
  }

  func testProfileChangesDropLateReadsAndWritesAndMissingPluginStopsPolling() async throws {
    let old = try session("first")
    let new = try session("second")
    let card = try review(1)
    let receipt = try review(1, saved: true)
    let form = ClassificationForm()
    let missing = ClassificationReviewClient(list: { _ in throw RESTError.notFound }, save: { _, _ in throw RESTError.notFound })
    await form.refresh(old, using: .init(list: { _ in
      let available = await form.refresh(new, using: missing)
      XCTAssertFalse(available)
      return [card]
    }, save: { _, _ in throw RESTError.notFound }))
    XCTAssertNil(form.suggested)
    await form.refresh(old, using: .init(list: { _ in [card] }, save: { _, _ in throw RESTError.notFound }))
    form.open(card)
    form.select(.outside)
    form.submit()
    await form.save(using: .init(list: { _ in [] }, save: { _, _ in
      await form.refresh(new, using: missing)
      return receipt
    }))
    XCTAssertNil(form.suggested)
    XCTAssertNil(form.draft)
    XCTAssertEqual(form.session, new)
  }
}
