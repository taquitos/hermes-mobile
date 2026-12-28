import Foundation
import Testing
@testable import HermesKit

extension RESTTransportSuite {
  /// Exercise the live adapter against the offline REST stub. These tests also
  /// cover prompts where the classifier deliberately did not take the maximum.
  struct ClassificationReviewTests {
    private let base = URL(string: "https://test.invalid")!
    private let turn = String(repeating: "a", count: 64)
    private let card = """
    {"name":"review_prompt_classification",
     "question":"Was this prompt classified correctly? Select the correct classification",
     "label":"other","choice":null,"revision":0,
     "scores":{"other":0.3,"general":0.1,"coding":0.4,"defensive_security":0.08,"unclear":0.12}}
    """

    private func page() -> String {
      #"{"reviews":[{"turn":"\#(turn)","number":4,\#(card.dropFirst())]}"#
    }

    private func client(tokens: BearerTokenStore = BearerTokenStore()) -> ClassificationReviewClient {
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [MockURLProtocol.self]
      return .live(session: URLSession(configuration: config), tokens: tokens)
    }

    private func scope() throws -> ClassificationSession {
      let connection = ServerConnection(baseURL: base, token: "token")
      var chat = ChatFeature.State(connection: connection, resumeStoredID: "stored", profileName: "work")
      chat.liveSessionID = "ephemeral"
      return try #require(ClassificationSession(chat))
    }

    @Test func theProfileAndStoredSessionAreExplicitButNoPromptIsSent() async throws {
      let connection = ServerConnection(baseURL: base, token: "token")
      var unpersisted = ChatFeature.State(connection: connection)
      unpersisted.liveSessionID = "live-only"
      #expect(ClassificationSession(unpersisted) == nil)
      MockURLProtocol.set(json: page())
      let rows = try await client().list(scope())
      let request = try #require(MockURLProtocol.lastRequest)
      #expect(request.value(forHTTPHeaderField: "X-Hermes-Session-Token") == "token")
      #expect(request.httpMethod == "POST")
      #expect(request.url?.path == "/api/plugins/homerouter-defaults/classification/session")
      #expect(request.url?.query == "profile=work")
      let body = try JSONDecoder().decode([String: String].self, from: mockRequestBody(request))
      #expect(body == ["session": "stored"])
      let row = try #require(rows.first)
      #expect(row.number == 4)
      #expect(row.prediction.label == .other)
      #expect(ClassificationDraft(row).selection == .other)
      #expect(row.prediction.scores["coding"] == 0.4)
      #expect(row.prediction.scores["other"] == 0.3)
      #expect(ClassificationChoice.other.title == "Specialist topic")
      #expect(ClassificationChoice.outside.title == "Other")
      #expect(row.prediction.scores["outside"] == nil)
      #expect(row.prediction.scores["skip"] == nil)
    }

    @Test func saveOtherSkipAndEditUseTheDisplayedRevisionAndKeepTheModelPick() async throws {
      let client = client()
      let scope = try scope()
      MockURLProtocol.set(json: page())
      var row = try #require(try await client.list(scope).first)
      let choices: [ClassificationChoice] = [.outside, .skip, .defensiveSecurity, .defensiveSecurity]
      for (index, choice) in choices.enumerated() {
        var draft = ClassificationDraft(row)
        draft.selection = choice
        let answer = card.replacingOccurrences(of: "null", with: "\"\(choice.rawValue)\"")
          .replacingOccurrences(of: "\"revision\":0", with: "\"revision\":\(min(3, index + 1))")
        MockURLProtocol.set(json: answer)
        row = try await client.save(scope, draft)
        let request = try #require(MockURLProtocol.lastRequest)
        #expect(request.url?.path == "/api/plugins/homerouter-defaults/classification/review")
        #expect(request.url?.query == "profile=work")
        #expect(request.httpMethod == "POST")
        let body = try #require(try JSONSerialization.jsonObject(with: mockRequestBody(request)) as? NSDictionary)
        let expected: NSDictionary = [
          "session": "stored", "turn": turn, "revision": index, "choice": choice.rawValue,
        ]
        #expect(body == expected)
        #expect(row.id == turn)
        #expect(row.prediction.label == .other)
        #expect(ClassificationDraft(row).selection == choice)
      }
    }

    @Test func bearerAuthIsResolvedForTheDashboardAndAbsentProfileIsOmitted() async throws {
      let now = Date(timeIntervalSince1970: 5000)
      let tokens = BearerTokenStore(now: { now }, refreshLeeway: 120)
      let auth = BearerSession(
        accessToken: "AT", refreshToken: "RT", expiresAt: 5600, provider: "nous", userID: "u"
      )
      tokens.seed(auth, baseURL: base, persist: { _ in })
      let chat = ChatFeature.State(connection: ServerConnection(baseURL: base, auth: .bearer(auth)), resumeStoredID: "s")
      let target = try #require(ClassificationSession(chat))
      MockURLProtocol.set(json: #"{"reviews":[]}"#)
      let rows = try await client(tokens: tokens).list(target)
      #expect(rows.isEmpty)
      let request = try #require(MockURLProtocol.lastRequest)
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer AT")
      #expect(request.value(forHTTPHeaderField: "X-Hermes-Session-Token") == nil)
      #expect(request.url?.query == nil)
    }

    @Test func malformedAndAmbiguousRowsOrMismatchedReceiptsCannotBeUsed() async throws {
      let client = client()
      let scope = try scope()
      for (original, replacement) in [
        ("0.08", "-0.1"), ("0.4", "0.5"), ("null", "\"outside\""), ("null", "\"unknown\""),
        ("\"label\":\"other\"", "\"label\":\"skip\""), (turn, "not-a-turn"),
        ("\"number\":4", "\"number\":0"), ("classified correctly", "private"),
        ("defensive_security", "unscored"), ("review_prompt_classification", "run_tool"),
      ] {
        MockURLProtocol.set(json: page().replacingOccurrences(of: original, with: replacement))
        await #expect(throws: RESTError.decoding) { try await client.list(scope) }
      }
      let row = #"{"turn":"\#(turn)","number":1,\#(card.dropFirst())"#
      MockURLProtocol.set(json: #"{"reviews":[\#(row),\#(row)]}"#)
      await #expect(throws: RESTError.decoding) { try await client.list(scope) }
      MockURLProtocol.set(json: page())
      let first = try #require(try await client.list(scope).first)
      let draft = ClassificationDraft(first)
      MockURLProtocol.set(json: card)
      await #expect(throws: RESTError.decoding) { try await client.save(scope, draft) }
      MockURLProtocol.set(status: 409, json: #"{"detail":"stale"}"#)
      await #expect(throws: RESTError.server(status: 409, detail: "stale")) {
        try await client.save(scope, draft)
      }
      #expect(MockURLProtocol.requests.count == 1)
      MockURLProtocol.set(status: 404)
      await #expect(throws: RESTError.notFound) { try await client.list(scope) }
    }
  }
}
