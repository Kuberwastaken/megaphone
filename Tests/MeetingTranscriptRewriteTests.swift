import Foundation

/// Meeting transcripts are post-processed after recognition. These tests pin
/// down that the post-processing never damages text the recogniser got
/// right: ordinary words, contractions, numbers, and the user's own lines.
enum MeetingTranscriptRewriteTests {
    static func run() {
        testAttendeeAndDictionaryTermsAreTheOnlyUserTerms()
        testNamesAndTermsNeverOverwriteOrdinaryWords()
        testContractionsAndNumbersSurvive()
        testTermsSaidLaterNeverRewriteEarlierLines()
        testMisheardNamesAndTermsAreStillFixed()
        testTechnicalContextNeverRewritesOrdinaryWordsOrNames()
        testOnlyGenuineStuttersAreCollapsed()
        testRepliesAndAgreementAreNeverTreatedAsEcho()
        testOnlyANearVerbatimLongLineIsAnEcho()
        testEveryViewOfTheTranscriptUsesTheSameEchoRule()
        if !failures.isEmpty {
            fatalError("MeetingTranscriptRewriteTests: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
    }

    // MARK: - Term correction

    /// A stand-in for the system spell checker: these words are ordinary.
    private static let everyday: Set<String> = Set("""
    i we you it is a an the to of and in on at as that this what so should could would will can do did \
    mean main ship branch green take queue moved checkout improved well one picked bill ask about it \
    upload open ticket said she yesterday last week pick up for me the deploy review there need with \
    fresh disk format
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static func knowsWord(_ word: String) -> Bool { everyday.contains(word.lowercased()) }

    private static func corrected(
        _ lines: [String],
        attendees: [String] = [],
        dictionary: [String] = [],
        packTerms: [String] = [],
        isOrdinary: (String) -> Bool = knowsWord
    ) -> [String] {
        let segments = lines.enumerated().map { index, text in
            MeetingSegment(speaker: .them, start: Double(index) * 60, end: Double(index) * 60 + 5, text: text)
        }
        let userTerms = MeetingTermCorrector.userTerms(attendees: attendees, dictionaryTerms: dictionary)
        return MeetingTermCorrector.correct(
            segments, userTerms: userTerms, packTerms: packTerms,
            isOrdinary: isOrdinary, isEverydayTerm: knowsWord
        ).map(\.text)
    }

    private static func testAttendeeAndDictionaryTermsAreTheOnlyUserTerms() {
        expectEqual(
            MeetingTermCorrector.userTerms(attendees: ["Meena Rao", "sam@acme.com", "Meena Rao"], dictionaryTerms: ["Acme", "Kaggle"]),
            ["Meena Rao", "Meena", "Sam", "Acme", "Kaggle"]
        )
    }

    private static func testNamesAndTermsNeverOverwriteOrdinaryWords() {
        let lines = [
            "I mean we should ship.",
            "The main branch is green.",
            "We improved that as well.",
        ]
        expectEqual(corrected(lines, attendees: ["Meena Rao"], packTerms: ["AWS"]), lines)
    }

    private static func testContractionsAndNumbersSurvive() {
        // Terms that end in digits are exactly what used to land inside a
        // contraction ("we'll" -> "we'L1").
        let lines = [
            "We'll take the L1 queue.",
            "We've moved to checkout V2.",
            "The one we picked.",
        ]
        expectEqual(corrected(lines, packTerms: ["L1", "V2", "4.one"]), lines)
        // Even when the spell checker cannot vouch for a short word.
        let shaky: (String) -> Bool = { !["as", "ll", "ve", "one"].contains($0.lowercased()) }
        expectEqual(corrected(lines, packTerms: ["L1", "V2", "4.one"], isOrdinary: shaky), lines)
    }

    private static func testTermsSaidLaterNeverRewriteEarlierLines() {
        // A term said once late in the call, and words the spell checker can
        // not vouch for earlier on: the earlier lines must stay as spoken.
        let shaky: (String) -> Bool = { !["as", "ll", "ve", "one"].contains($0.lowercased()) }
        let lines = [
            "I mean we improved that as well.",
            "We'll pick the one with the L1 cache.",
            "The AWS bill came in.",
        ]
        expectEqual(corrected(lines, attendees: ["Meena Rao"], isOrdinary: shaky), lines)
    }

    private static func testMisheardNamesAndTermsAreStillFixed() {
        expectEqual(corrected(["Ask Priyanca about it."], attendees: ["Priyanka Shah"]), ["Ask Priyanka about it."])
        expectEqual(corrected(["Upload it to Cagle."], dictionary: ["Kaggle"]), ["Upload it to Kaggle."])
        // A glossary term is reached from a word that isn't a real one...
        expectEqual(corrected(["Deploy it on cuber netes."], packTerms: MeetingVocabulary.glossary),
                    ["Deploy it on Kubernetes."])
        // ...but two real words only join into a term the user added.
        expectEqual(corrected(["Format a fresh disk."], packTerms: MeetingVocabulary.glossary),
                    ["Format a fresh disk."])
        expectEqual(corrected(["Open the fresh disk ticket."], dictionary: ["Freshdesk"]),
                    ["Open the Freshdesk ticket."])
    }

    // MARK: - Technical homophones

    private static func testTechnicalContextNeverRewritesOrdinaryWordsOrNames() {
        // The call is clearly technical...
        let hits = MeetingTermCorrection.markerHits(in: "The production query goes through the integration API.")
        expect(MeetingTermCorrection.isTechnical(hits: hits), "a technical call clears the marker threshold")
        // ...and these words still mean what they say.
        for line in [
            "Cash on delivery is still the default.",
            "Jason will check the numbers.",
            "The colonel signed off on it.",
            "The red is too bright on the banner.",
            "I'll dock her an hour for that.",
            "My sequel to the launch post is drafted.",
            "There is no sequel planned.",
            "Start each sprint with a fresh desk.",
            "Format a fresh disk for the build box.",
            "We tape out two asics this year.",
            "Our MCD figures are in.",
            "We swapped engine x for engine y.",
            "Can you get hub access for the new hire?",
        ] {
            expectEqual(MeetingTermCorrection.correct(line), line)
        }
        // Heard forms that are not real words or phrases are still fixed.
        expectEqual(MeetingTermCorrection.correct("move it to post gres"), "move it to Postgres")
        expectEqual(MeetingTermCorrection.correct("push it to git hub"), "push it to GitHub")
        expectEqual(MeetingTermCorrection.correct("file it in fresh discuss"), "file it in Freshdesk")
    }

    // MARK: - Repeated words

    private static func testOnlyGenuineStuttersAreCollapsed() {
        // A short function word said twice in a row is a stutter.
        expectEqual(MeetingTranscriptCleanup.clean("So the the cache is ready"), "So the cache is ready")
        expectEqual(MeetingTranscriptCleanup.clean("I I think we we should ship"), "I think we should ship")
        expectEqual(MeetingTranscriptCleanup.clean("It it works"), "It works")
        // A filler between the two still leaves a stutter.
        expectEqual(MeetingTranscriptCleanup.clean("the um the cache"), "The cache")

        for line in [
            // Never across sentence punctuation or a comma.
            "We shipped it. It works.",
            "Is it? It is.",
            "Do that, that is the plan.",
            // Never digits or number words.
            "Call five five two zero.",
            "The code is 5 5 2 0.",
            "It was one one hundred.",
            // Never emphasis, and never content words.
            "That is very very good.",
            "No no no, the other one.",
            "She had had enough.",
            "We need more more tests.",
        ] {
            expectEqual(MeetingTranscriptCleanup.clean(line), line)
        }
    }

    // MARK: - Echo

    private static func seg(_ speaker: MeetingSpeaker, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> MeetingSegment {
        MeetingSegment(speaker: speaker, start: start, end: end, text: text)
    }

    private static func mine(_ segments: [MeetingSegment]) -> [String] {
        MeetingTranscript.removingEchoes(segments).filter { $0.speaker == .me }.map(\.text)
    }

    private static func testRepliesAndAgreementAreNeverTreatedAsEcho() {
        // Talking over the end of someone's sentence, sharing everyday words.
        expectEqual(mine([
            seg(.them, 0, 2.5, "Yeah, I think we can do that."),
            seg(.me, 1.5, 6, "So what I was thinking is that we can ship the first version this week."),
        ]), ["So what I was thinking is that we can ship the first version this week."])
        // Agreeing by repeating part of what was just said.
        expectEqual(mine([
            seg(.them, 10, 14, "We can do that next sprint if the review is done."),
            seg(.me, 13, 15, "Yes exactly, we can do that."),
        ]), ["Yes exactly, we can do that."])
        // A short reply while the other side is still mid-sentence.
        expectEqual(mine([
            seg(.them, 20, 26, "And then the plan is to roll it out to everyone on Monday."),
            seg(.me, 22, 22.6, "Okay."),
            seg(.me, 23, 24, "Right, Monday."),
        ]), ["Okay.", "Right, Monday."])
        // A short line said back word for word is still the user's.
        expectEqual(mine([
            seg(.them, 30, 32, "Ship it on Friday."),
            seg(.me, 30.2, 32.1, "Ship it on Friday."),
        ]), ["Ship it on Friday."])
    }

    private static func testOnlyANearVerbatimLongLineIsAnEcho() {
        let long = "We should move the launch to next Thursday afternoon because the vendor is late."
        // The mic picks the call up through the speakers: the same long line,
        // a moment after the system track.
        expectEqual(mine([seg(.them, 10, 15, long), seg(.me, 10.3, 15.2, long.lowercased())]), [])
        // One word misheard in twelve is still the same line.
        expectEqual(mine([
            seg(.them, 10, 15, long),
            seg(.me, 10.3, 15.2, "we should move the lunch to next Thursday afternoon because the vendor is late"),
        ]), [])
        // The tail of a longer system line, heard part way through it.
        expectEqual(mine([
            seg(.them, 40, 52, "Okay so here is the update. " + long + " Any questions?"),
            seg(.me, 44, 50, long),
        ]), [])
        // Repeating it back much later is the user speaking.
        expectEqual(mine([seg(.them, 10, 15, long), seg(.me, 25, 30, long)]), [long])
        // Saying it first, before the other side repeats it, is the user too.
        expectEqual(mine([seg(.me, 60, 65, long), seg(.them, 63, 68, long)]), [long])
        // Half the words in common is a conversation, not an echo.
        expectEqual(mine([
            seg(.them, 70, 75, long),
            seg(.me, 71, 76, "If the vendor is late we should move the review instead of the launch."),
        ]), ["If the vendor is late we should move the review instead of the launch."])
    }

    private static func testEveryViewOfTheTranscriptUsesTheSameEchoRule() {
        let long = "We should move the launch to next Thursday afternoon because the vendor is late."
        var record = MeetingRecord(title: "Launch sync", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = [
            seg(.them, 10, 15, long),
            seg(.me, 10.3, 15.2, long),
            seg(.them, 20, 22.5, "Yeah, I think we can do that."),
            seg(.me, 21.5, 26, "So what I was thinking is that we can ship the first version this week."),
        ]
        let shown = MeetingTranscript.readable(record.segments).map(\.text)
        expectEqual(shown, [long, "Yeah, I think we can do that.", "So what I was thinking is that we can ship the first version this week."])
        let markdown = MeetingMarkdown.render(record)
        expect(markdown.components(separatedBy: "Thursday afternoon").count == 2, "the echo is not exported")
        expect(markdown.contains("**[00:21] You:** So what I was thinking"), "the user's reply is exported")
    }

    // MARK: - Helpers

    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        if !condition { failures.append("  line \(line): \(message)") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        if actual != expected { failures.append("  line \(line): expected \(expected), got \(actual)") }
    }
}
