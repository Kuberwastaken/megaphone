import Foundation

enum SmartCleanupChunkerTests {
    static func run() {
        testNothingIsHandedOutBeforeThereIsEnoughText()
        testChunksAreCutAtSentenceBoundariesWithinTheSizeWindow()
        testChunksAndPendingTextAlwaysAddUpToWhatWasReceived()
        testTheLastCompleteSentenceIsAlwaysHeldBack()
        testATrailingCommandStaysInTheTail()
        testASpokenCorrectionStaysWithWhatItCorrects()
        testNumbersAreNeverSplit()
        testAbbreviationsAndInitialsAreNotSentenceEnds()
        testURLsAndEmailAddressesAreNotSplit()
        testEllipsesAreNotSentenceEnds()
        testAPauseBeforeAContinuationWordIsNotASentenceEnd()
        testClosingQuotesStayWithTheirSentence()
        testOneVeryLongSentenceIsStillHandedOutWhole()
        testTailIsWhatFollowsTheHandedOutText()
        testWhitespaceDifferencesDoNotBreakThePrefixCheck()
        testAnyMismatchDiscardsTheStreamedWork()
        testAPrefixThatEndsMidWordIsAMismatch()
        testIdentityCleanupReassemblesTheTranscriptExactly()
        testAssemblyPreservesOrder()
        testAssemblyKeepsListLinesOnTheirOwnLines()
        testStatusMessages()
    }

    // MARK: - Fixtures

    /// Invented sentences of ordinary dictation length (60–120 characters).
    private static let sentences = [
        "The quarterly planning document needs a section on hiring for the support team.",
        "We agreed to move the launch review to the second week of next month.",
        "Please make sure the onboarding checklist covers laptop setup and account access.",
        "The vendor sent a revised quote that is about 3.5 percent lower than last year.",
        "I think the dashboard should show weekly active users instead of daily numbers.",
        "Can you check whether the export job still fails on files larger than two gigabytes?",
        "Let's keep the meeting short and focus on the three open questions from Tuesday.",
        "The design team wants feedback on the new settings screen by Friday afternoon.",
        "Remember to update the release notes once the translation fixes are merged.",
        "Overall the migration went well, but the search index took longer than expected.",
        "We should write down the rollback steps before the next database upgrade.",
        "The customer asked for a summary of the outage and a timeline for the fix.",
    ]

    private static func longDictation(sentenceCount: Int) -> String {
        (0..<sentenceCount).map { sentences[$0 % sentences.count] }.joined(separator: " ")
    }

    /// Feeds `text` in pieces of the given sizes (cycling), draining every
    /// chunk the chunker is willing to hand out after each piece.
    private static func stream(
        _ text: String,
        pieceSizes: [Int] = [37],
        afterEachPiece: ((SmartCleanupChunker) -> Void)? = nil
    ) -> (chunks: [String], chunker: SmartCleanupChunker) {
        var chunker = SmartCleanupChunker()
        var chunks: [String] = []
        var rest = Substring(text)
        var sizeIndex = 0
        while !rest.isEmpty {
            let size = max(1, pieceSizes[sizeIndex % pieceSizes.count])
            sizeIndex += 1
            let piece = rest.prefix(size)
            rest = rest.dropFirst(piece.count)
            chunker.append(String(piece))
            while let chunk = chunker.nextChunk() { chunks.append(chunk) }
            afterEachPiece?(chunker)
        }
        return (chunks, chunker)
    }

    // MARK: - Chunking

    private static func testNothingIsHandedOutBeforeThereIsEnoughText() {
        let (chunks, _) = stream(longDictation(sentenceCount: 3))
        expect(chunks.isEmpty, "about 240 characters is too little to be worth a separate chunk")
    }

    private static func testChunksAreCutAtSentenceBoundariesWithinTheSizeWindow() {
        let text = longDictation(sentenceCount: 40)
        let (chunks, _) = stream(text)
        expect(chunks.count >= 6, "a long dictation yields several chunks, got \(chunks.count)")
        for chunk in chunks {
            let length = chunk.count
            expect(length >= SmartCleanupChunker.shortestChunk, "chunk too short (\(length)): \(chunk)")
            expect(length <= SmartCleanupChunker.longestChunk, "chunk too long (\(length)): \(chunk)")
            let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            expect(trimmed.last.map { ".!?".contains($0) } == true, "chunk does not end a sentence: \(chunk)")
            expect(sentences.contains { trimmed.hasPrefix($0) }, "chunk does not start a sentence: \(chunk)")
        }
    }

    private static func testChunksAndPendingTextAlwaysAddUpToWhatWasReceived() {
        let text = longDictation(sentenceCount: 30)
        for sizes in [[1], [7], [37], [120, 3, 55], [500]] {
            var received = ""
            var chunker = SmartCleanupChunker()
            var chunks: [String] = []
            var rest = Substring(text)
            var index = 0
            while !rest.isEmpty {
                let piece = String(rest.prefix(sizes[index % sizes.count]))
                index += 1
                rest = rest.dropFirst(piece.count)
                received += piece
                chunker.append(piece)
                while let chunk = chunker.nextChunk() { chunks.append(chunk) }
                expectEqual(chunks.joined() + chunker.pending, received,
                            "no character is dropped or duplicated (pieces \(sizes))")
                expectEqual(chunker.handedOut, chunks.joined(), "handedOut is exactly the chunks so far")
            }
        }
    }

    private static func testTheLastCompleteSentenceIsAlwaysHeldBack() {
        let text = longDictation(sentenceCount: 30)
        _ = stream(text, pieceSizes: [11, 29]) { chunker in
            // Whatever has been received, the newest complete sentence (and
            // anything after it) is still pending.
            let received = chunker.handedOut + chunker.pending
            guard let lastComplete = sentences.filter({ received.contains($0) }).max(by: {
                received.range(of: $0, options: .backwards)!.lowerBound
                    < received.range(of: $1, options: .backwards)!.lowerBound
            }) else { return }
            let lastStart = received.range(of: lastComplete, options: .backwards)!.lowerBound
            expect(received.distance(from: received.startIndex, to: lastStart) >= chunker.handedOut.count,
                   "the newest complete sentence was handed out: \(lastComplete)")
        }
    }

    private static func testATrailingCommandStaysInTheTail() {
        let body = longDictation(sentenceCount: 12)
        for command in ["Press enter.", "Scratch that.", "press enter"] {
            let text = body + " " + command
            let (chunks, chunker) = stream(text, pieceSizes: [23])
            expect(!chunks.joined().lowercased().contains(command.lowercased()), "a trailing command was cleaned early")
            let tail = chunker.remainingTail(of: text) ?? ""
            expect(tail.hasSuffix(command), "the tail keeps the trailing command, got \(tail)")
        }
    }

    private static func testASpokenCorrectionStaysWithWhatItCorrects() {
        // "Scratch that" mid-dictation refers to the sentence before it; the
        // model can only drop that sentence if both are in one piece.
        let body = longDictation(sentenceCount: 4)
        for marker in ["Scratch that.", "No actually, make it Wednesday.", "Sorry, I meant the second week.", "I mean the other report.", "Wait, not that one."] {
            let text = body + " Let's meet on Thursday. " + marker + " " + longDictation(sentenceCount: 8)
            let (chunks, _) = stream(text, pieceSizes: [19])
            for chunk in chunks {
                expect(!chunk.hasSuffix("Let's meet on Thursday."), "a chunk ended right before the correction \"\(marker)\"")
            }
            let ends = SmartCleanupChunker.sentenceEnds(in: "Let's meet on Thursday. " + marker + " It works.")
            expectEqual(ends.count, 2, "no sentence end before the correction \"\(marker)\"")
        }
        expectEqual(SmartCleanupChunker.sentenceEnds(in: "The plan is set. Sorryville is a town. Waiters were busy. It works.").count, 4,
                    "a correction opener must be the whole opening word")
    }

    /// Mixes `sentence` into a long dictation, streams it in several piece
    /// sizes, and checks that no chunk boundary falls inside `protected`.
    private static func expectNeverSplits(_ protected: String, in sentence: String, file: StaticString = #file, line: UInt = #line) {
        let text = (0..<24).map { index in
            index.isMultiple(of: 3) ? sentence : sentences[index % sentences.count]
        }.joined(separator: " ")
        var protectedRanges: [Range<Int>] = []
        var searchStart = text.startIndex
        while let found = text.range(of: protected, range: searchStart..<text.endIndex) {
            let lower = text.distance(from: text.startIndex, to: found.lowerBound)
            protectedRanges.append(lower..<(lower + protected.count))
            searchStart = found.upperBound
        }
        expect(protectedRanges.count >= 4, "fixture contains the protected text", file: file, line: line)
        for sizes in [[1], [13], [41]] {
            let (chunks, _) = stream(text, pieceSizes: sizes)
            expect(chunks.count >= 2, "fixture produced chunks", file: file, line: line)
            var cut = 0
            for chunk in chunks {
                cut += chunk.count
                for range in protectedRanges {
                    expect(!(range.lowerBound < cut && cut < range.upperBound),
                           "a chunk boundary split \"\(protected)\" (pieces \(sizes))", file: file, line: line)
                }
            }
        }
    }

    private static func testNumbersAreNeverSplit() {
        expectNeverSplits("3.5 percent", in: "The vendor sent a quote that is about 3.5 percent lower than the one we got last spring.")
        expectNeverSplits("v2.10. Then", in: "We are pinned to v2.10. Then again the newer build has not been tested on the older laptops yet.")
        expect(SmartCleanupChunker.sentenceEnds(in: "It costs 1,250.75 dollars. Okay. Fine.").count == 3,
               "a decimal point is never a sentence end")
    }

    private static func testAbbreviationsAndInitialsAreNotSentenceEnds() {
        let samples = [
            "I spoke with Dr. Rivera about the schedule. It works. Fine.",
            "Bring snacks, e.g. fruit or crackers, to the offsite. It helps. Fine.",
            "The memo from J. Doe covers the budget. It works. Fine.",
            "We compared the old plan vs. the new one in detail. It works. Fine.",
            "The office opens at 9 a.m. Monday through Friday. It works. Fine.",
            "Apples, pears, plums etc. Are all in the order. It works. Fine.",
        ]
        for sample in samples {
            expectEqual(SmartCleanupChunker.sentenceEnds(in: sample).count, 3, "abbreviation treated as a sentence end in: \(sample)")
        }
    }

    private static func testURLsAndEmailAddressesAreNotSplit() {
        let samples = [
            "The docs live at docs.example.com/guide/v2. Read them first. It works.",
            "Send the file to team@example.org. Thanks again. It works.",
            "Open https://example.com/a.b?c=d. Then log in. It works.",
        ]
        for sample in samples {
            // A URL that ends a sentence is held with the next one rather
            // than risk cutting inside it.
            expectEqual(SmartCleanupChunker.sentenceEnds(in: sample).count, 2, "URL or address split in: \(sample)")
        }
        expectNeverSplits("docs.example.com/guide", in: "The documentation lives at docs.example.com/guide and covers every endpoint we expose today.")
    }

    private static func testEllipsesAreNotSentenceEnds() {
        expectEqual(SmartCleanupChunker.sentenceEnds(in: "Then I will... Head over to the office. It works. Fine.").count, 3,
                    "an ellipsis is a pause, not a sentence end")
        expectEqual(SmartCleanupChunker.sentenceEnds(in: "Then I will… Head over to the office. It works. Fine.").count, 3,
                    "a typographic ellipsis is a pause, not a sentence end")
        expectNeverSplits("will... Head", in: "Then I will... Head over to the office once the morning standup with the platform team is done.")
    }

    private static func testAPauseBeforeAContinuationWordIsNotASentenceEnd() {
        // SpeechAnalyzer turns pauses into periods; minimal punctuation joins
        // "the meeting. To Thursday" back together, so it must stay in one chunk.
        expectEqual(SmartCleanupChunker.sentenceEnds(in: "We moved the meeting. To Thursday. It works. Fine.").count, 3,
                    "a period before a continuation word is a pause")
        expectEqual(SmartCleanupChunker.sentenceEnds(in: "We moved the meeting. And then we left. It works.").count, 2,
                    "a period before \"And\" is a pause")
        expectEqual(SmartCleanupChunker.sentenceEnds(in: "We moved the meeting. then we left. It works.").count, 2,
                    "a lowercase word never starts a sentence")
    }

    private static func testClosingQuotesStayWithTheirSentence() {
        let text = "She said \"ship it.\" Then she left the room. It works. Fine."
        let ends = SmartCleanupChunker.sentenceEnds(in: text)
        expectEqual(ends.count, 4, "a quoted sentence end is a sentence end")
        if let first = ends.first {
            expectEqual(String(text[..<first]), "She said \"ship it.\"", "the closing quote stays with its sentence")
        }
    }

    private static func testOneVeryLongSentenceIsStillHandedOutWhole() {
        let long = "We need to " + Array(repeating: "check the logs and the metrics and the alerts", count: 14).joined(separator: " and ") + " before we decide."
        let text = [long, sentences[0], sentences[1], sentences[2]].joined(separator: " ")
        let (chunks, _) = stream(text)
        expectEqual(chunks.count, 1, "a sentence longer than the window is handed out on its own")
        expectEqual(chunks.first, long, "and never split")
    }

    // MARK: - Prefix check and tail

    private static func testTailIsWhatFollowsTheHandedOutText() {
        let text = longDictation(sentenceCount: 20)
        let (chunks, chunker) = stream(text)
        expect(!chunks.isEmpty, "fixture produced chunks")
        let tail = chunker.remainingTail(of: text)
        expectEqual(tail, chunker.pending.trimmingCharacters(in: .whitespacesAndNewlines), "the tail is the pending text")
        expectEqual(StreamedCleanupAssembly.remainingTail(of: text, afterStreamed: chunks), tail,
                    "the static check agrees with the chunker")
        expectEqual(StreamedCleanupAssembly.remainingTail(of: text, afterStreamed: []), text,
                    "with nothing streamed the tail is everything")
    }

    private static func testWhitespaceDifferencesDoNotBreakThePrefixCheck() {
        let streamed = ["First sentence here.", "  Second one\nhere."]
        let final = "First sentence here. Second one here.  Third and last."
        expectEqual(StreamedCleanupAssembly.remainingTail(of: final, afterStreamed: streamed), "Third and last.",
                    "whitespace differences are ignored")
        expectEqual(StreamedCleanupAssembly.remainingTail(of: "First sentence here. Second one here.", afterStreamed: streamed), "",
                    "an exact match leaves an empty tail")
    }

    private static func testAnyMismatchDiscardsTheStreamedWork() {
        let streamed = ["We will ship on Monday.", " The review is done."]
        expectEqual(StreamedCleanupAssembly.remainingTail(of: "We will ship on Tuesday. The review is done. Done.", afterStreamed: streamed), nil,
                    "a revised word discards everything")
        expectEqual(StreamedCleanupAssembly.remainingTail(of: "We will ship on Monday.", afterStreamed: streamed), nil,
                    "a final transcript shorter than what was streamed discards everything")
        expectEqual(StreamedCleanupAssembly.remainingTail(of: "we will ship on Monday. The review is done.", afterStreamed: streamed), nil,
                    "a changed capital discards everything")
    }

    private static func testAPrefixThatEndsMidWordIsAMismatch() {
        expectEqual(StreamedCleanupAssembly.remainingTail(of: "We sell cats. More text.", afterStreamed: ["We sell cat"]), nil,
                    "a tail must never start inside a word")
        expectEqual(StreamedCleanupAssembly.remainingTail(of: "Done.Next part.", afterStreamed: ["Done."]), nil,
                    "nor right after punctuation glued to the next word")
    }

    // MARK: - Assembly

    private static func testIdentityCleanupReassemblesTheTranscriptExactly() {
        for count in [8, 25, 60] {
            let text = longDictation(sentenceCount: count) + " And finally press enter"
            let (chunks, chunker) = stream(text, pieceSizes: [17, 5, 61])
            guard let tail = chunker.remainingTail(of: text) else {
                fatalError("prefix check failed on an unchanged transcript")
            }
            // Identity cleanup: every part is returned as it was given.
            let assembled = StreamedCleanupAssembly.join(chunks + [tail])
            expectEqual(assembled, text, "identity cleanup must reproduce the transcript (\(count) sentences)")
            let nonSpace = { (s: String) in s.filter { !$0.isWhitespace } }
            expectEqual(nonSpace(assembled), nonSpace(text), "no character dropped or duplicated")
        }
    }

    private static func testAssemblyPreservesOrder() {
        expectEqual(StreamedCleanupAssembly.join(["One.", " Two. ", "", "  ", "Three."]), "One. Two. Three.",
                    "parts are joined in order with single spaces, empty parts dropped")
    }

    private static func testAssemblyKeepsListLinesOnTheirOwnLines() {
        // A blank line, or Markdown reads the prose as part of the last item.
        expectEqual(StreamedCleanupAssembly.join(["Things to buy:\n- Milk\n- Bread", "Then we head home."]),
                    "Things to buy:\n- Milk\n- Bread\n\nThen we head home.",
                    "prose after a list starts a new paragraph")
        expectEqual(StreamedCleanupAssembly.join(["The steps:\n1. Freeze\n2. Tag", "After that we ship."]),
                    "The steps:\n1. Freeze\n2. Tag\n\nAfter that we ship.",
                    "prose after a numbered list starts a new paragraph")
        expectEqual(StreamedCleanupAssembly.join(["Buy:\n- Milk", "- Bread\n- Eggs"]),
                    "Buy:\n- Milk\n- Bread\n- Eggs",
                    "a list continued in the next part stays one list")
        expectEqual(StreamedCleanupAssembly.join(["We need three things.", "1. Milk\n2. Bread"]),
                    "We need three things.\n1. Milk\n2. Bread",
                    "a list after prose starts on a new line")
    }

    private static func testStatusMessages() {
        expectEqual(
            StreamedCleanupSummary(partsCleanedByModel: 3, partsTotal: 3, tail: .cleanedByModel, releaseSeconds: 0.84).statusMessage,
            "Smart on-device cleanup succeeded (3 parts cleaned while speaking, 0.84s on release)",
            "all parts cleaned"
        )
        expectEqual(
            StreamedCleanupSummary(partsCleanedByModel: 1, partsTotal: 1, tail: .empty, releaseSeconds: 0.05).statusMessage,
            "Smart on-device cleanup succeeded (1 part cleaned while speaking, 0.05s on release)",
            "singular part"
        )
        expectEqual(
            StreamedCleanupSummary(partsCleanedByModel: 2, partsTotal: 3, tail: .basic, releaseSeconds: 1.2).statusMessage,
            "Smart on-device cleanup partly used basic cleanup (2 of 3 parts cleaned while speaking, ending: basic, 1.20s on release)",
            "some parts fell back"
        )
    }

    // MARK: - Helpers

    private static func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !condition {
            print("SmartCleanupChunkerTests failure at \(file):\(line): \(message)")
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if actual != expected {
            print("SmartCleanupChunkerTests failure at \(file):\(line): \(message)\n  expected: \(String(reflecting: expected))\n  actual:   \(String(reflecting: actual))")
            exit(1)
        }
    }
}
