import Foundation
import Testing
@testable import PolylensCore

@Suite("Translation batcher")
struct TranslationBatcherTests {
    @Test("splits batches at the configured maximum text count")
    func splitsAtMaxTexts() throws {
        let segments = (0..<121).map { TranslationSegment(id: "\($0)", text: "Text \($0)") }
        let batcher = TranslationBatcher(maximumTexts: 50)

        let batches = try batcher.batches(for: segments)

        #expect(batches.map(\.count) == [50, 50, 21])
    }

    @Test("splits batches before body exceeds byte limit")
    func splitsByByteLimit() throws {
        let text = String(repeating: "a", count: 80)
        let segments = (0..<5).map { TranslationSegment(id: "\($0)", text: text) }
        let batcher = TranslationBatcher(maximumTexts: 50, maximumBodyBytes: 240)

        let batches = try batcher.batches(for: segments)

        #expect(batches.count > 1)
        for batch in batches {
            let size = try batcher.bodySize(batch)
            #expect(size <= 240)
        }
    }

    @Test("throws when one segment cannot fit request body")
    func throwsForOversizedSingleSegment() throws {
        let segment = TranslationSegment(id: "oversized", text: String(repeating: "a", count: 500))
        let batcher = TranslationBatcher(maximumTexts: 50, maximumBodyBytes: 120)

        #expect(throws: PolylensError.requestTooLarge) {
            _ = try batcher.batches(for: [segment])
        }
    }
}
