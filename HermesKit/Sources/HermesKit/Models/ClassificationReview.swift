import Foundation

/// The five model labels and two human-only answers. "Other" never counts as a
/// vote for the model's specialist category, and a skip has no training label.
public enum ClassificationChoice: String, Codable, CaseIterable, Sendable {
  case coding
  case other
  case general
  case defensiveSecurity = "defensive_security"
  case unclear
  case outside
  case skip

  public var title: String {
    switch self {
    case .coding: "Coding and debugging"
    case .other: "Specialist topic"
    case .general: "Everyday tasks"
    case .defensiveSecurity: "Security and privacy"
    case .unclear: "Unclear or mixed"
    case .outside: "Other"
    case .skip: "Skip"
    }
  }

  static let scored = allCases.filter { $0 != .outside && $0 != .skip }
}

/// A model prediction and its latest review. The prediction never changes when
/// someone corrects the answer. Only a confirmed save changes the revision.
public struct PromptClassification: Equatable, Sendable, Decodable {
  public static let question = "Was this prompt classified correctly? Select the correct classification"
  public let label: ClassificationChoice
  public let scores: [String: Double]
  public let choice: ClassificationChoice?
  public let revision: Int

  /// Fields common to the prompt list and the acknowledgement of one save.
  private enum Keys: CodingKey {
    case name, question, label, scores, choice, revision
  }

  public init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Keys.self)
    label = try fields.decode(ClassificationChoice.self, forKey: .label)
    scores = try fields.decode([String: Double].self, forKey: .scores)
    choice = try fields.decode(ClassificationChoice?.self, forKey: .choice)
    revision = try fields.decode(Int.self, forKey: .revision)
    guard try fields.decode(String.self, forKey: .name) == "review_prompt_classification",
          try fields.decode(String.self, forKey: .question) == Self.question,
          ClassificationChoice.scored.contains(label),
          Set(scores.keys) == Set(ClassificationChoice.scored.map(\.rawValue)),
          scores.values.allSatisfy({ (0...1).contains($0) }),
          abs(scores.values.reduce(0, +) - 1) <= 1e-5,
          (0..<Int.max).contains(revision), (choice == nil) == (revision == 0)
    else {
      throw DecodingError.dataCorrupted(.init(
        codingPath: decoder.codingPath, debugDescription: "Invalid classification"
      ))
    }
  }
}

/// One scored turn. The number is for display. Only the turn identifier can
/// address a save, even if a new prompt arrives while the form is open.
public struct ClassificationReview: Identifiable, Decodable, Equatable, Sendable {
  public let id: String
  public let number: Int
  public let prediction: PromptClassification

  /// The list adds these fields to the common prediction data.
  private enum Keys: CodingKey { case turn, number }

  public init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Keys.self)
    id = try fields.decode(String.self, forKey: .turn)
    number = try fields.decode(Int.self, forKey: .number)
    prediction = try PromptClassification(from: decoder)
    guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          number > 0 else {
      throw DecodingError.dataCorrupted(.init(
        codingPath: decoder.codingPath, debugDescription: "Invalid prompt identifier"
      ))
    }
  }

  fileprivate init(original: Self, prediction: PromptClassification) {
    id = original.id
    number = original.number
    self.prediction = prediction
  }
}

/// A draft is local until Save. Cancel discards the draft. Reopening prefers
/// the saved answer, even when the model picked a different label.
public struct ClassificationDraft: Equatable, Sendable {
  public let review: ClassificationReview
  public var selection: ClassificationChoice

  public init(_ review: ClassificationReview) {
    self.review = review
    selection = review.prediction.choice ?? review.prediction.label
  }

  /// A repeat save keeps the revision. A changed answer advances it exactly once.
  func confirmed(by receipt: PromptClassification) -> ClassificationReview? {
    let before = review.prediction
    guard receipt.choice == selection, receipt.label == before.label,
          receipt.scores == before.scores,
          receipt.revision == before.revision + (before.choice == selection ? 0 : 1)
    else { return nil }
    return ClassificationReview(original: review, prediction: receipt)
  }
}
