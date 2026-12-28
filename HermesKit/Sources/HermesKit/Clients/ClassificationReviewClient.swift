import ComposableArchitecture
import DependenciesMacros
import Foundation

extension ChatFeature.State {
  /// Gate reads on a connected chat without observing the streaming transcript.
  public var classificationSession: ClassificationSession? {
    status == .ready ? ClassificationSession(self) : nil
  }
}

/// Use the current chat's saved session and profile, never the transient
/// WebSocket handle or whichever profile happens to be open in Settings.
public struct ClassificationSession: Equatable, Sendable {
  public let connection: ServerConnection
  public let session: String
  public let profile: String?

  public init?(_ chat: ChatFeature.State) {
    guard let id = chat.filePreviewSessionID, !id.isEmpty else { return nil }
    connection = chat.connection
    session = id
    profile = chat.profileName
  }

  private func endpoint(_ action: String) throws -> URL {
    let query = profile.map { [URLQueryItem(name: "profile", value: $0)] } ?? []
    return try makeURL(
      connection.baseURL, "/api/plugins/homerouter-defaults/classification/" + action, query: query
    )
  }

  fileprivate func post<Response: Decodable>(
    _ draft: ClassificationDraft?, using session: URLSession, tokens: BearerTokenStore
  ) async throws -> Response {
    var fields: [String: Any] = ["session": self.session]
    if let draft {
      fields["turn"] = draft.review.id
      fields["choice"] = draft.selection.rawValue
      fields["revision"] = draft.review.prediction.revision
    }
    let body = try JSONSerialization.data(withJSONObject: fields)
    let auth = try await resolveAuth(for: connection, session: session, tokenStore: tokens)
    try Task.checkCancellation()
    return try await postJSON(
      endpoint(draft == nil ? "session" : "review"), body: body, auth: auth, session: session, timeout: 6
    )
  }
}

/// The dashboard authenticates this optional plugin like the other REST
/// routes. Neither the phone nor the chat model receives the router key.
@DependencyClient
public struct ClassificationReviewClient: Sendable {
  public var list: @Sendable (_ scope: ClassificationSession) async throws -> [ClassificationReview]
  public var save: @Sendable (
    _ scope: ClassificationSession, _ draft: ClassificationDraft
  ) async throws -> ClassificationReview
}

extension ClassificationReviewClient: DependencyKey {
  public static var liveValue: Self { .live() }

  /// Hosted chat layout tests have no dashboard. A save must still be stubbed explicitly.
  public static var testValue: Self {
    var client = Self()
    client.list = { _ in [] }
    return client
  }

  static func live(session: URLSession = .shared, tokens: BearerTokenStore = .shared) -> Self {
    Self(
      list: { scope in
        let page: ReviewPage = try await scope.post(nil, using: session, tokens: tokens)
        let rows = page.reviews
        guard rows.count <= 32, Set(rows.map(\.id)).count == rows.count,
              zip(rows, rows.dropFirst()).allSatisfy({ $0.number > $1.number })
        else { throw RESTError.decoding }
        return rows
      },
      save: { scope, draft in
        let receipt: PromptClassification = try await scope.post(draft, using: session, tokens: tokens)
        guard let row = draft.confirmed(by: receipt) else { throw RESTError.decoding }
        return row
      }
    )
  }

  /// The plugin lists only scored turns, newest first.
  private struct ReviewPage: Decodable {
    let reviews: [ClassificationReview]
  }
}
