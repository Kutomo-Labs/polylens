import Foundation

public struct TranslationBatcher: Sendable {
    public static let defaultMaximumTexts = 25
    public static let defaultMaximumBodyBytes = 64 * 1024

    private let maximumTexts: Int
    private let maximumBodyBytes: Int

    public init(
        maximumTexts: Int = Self.defaultMaximumTexts,
        maximumBodyBytes: Int = Self.defaultMaximumBodyBytes
    ) {
        self.maximumTexts = maximumTexts
        self.maximumBodyBytes = maximumBodyBytes
    }

    public func batches(for segments: [TranslationSegment]) throws -> [[TranslationSegment]] {
        var batches: [[TranslationSegment]] = []
        var current: [TranslationSegment] = []

        for segment in segments where !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let candidate = current + [segment]
            let candidateExceedsLimit = try bodySize(candidate) > maximumBodyBytes

            if candidate.count > maximumTexts || candidateExceedsLimit {
                if current.isEmpty {
                    throw PolylensError.requestTooLarge
                }
                batches.append(current)
                current = [segment]
            } else {
                current = candidate
            }
        }

        if !current.isEmpty {
            batches.append(current)
        }

        return batches
    }

    public func bodySize(_ segments: [TranslationSegment]) throws -> Int {
        try JSONEncoder().encode(["segments": segments]).count
    }
}
