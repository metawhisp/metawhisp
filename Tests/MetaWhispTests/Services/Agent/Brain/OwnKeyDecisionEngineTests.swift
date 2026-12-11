import XCTest
@testable import MetaWhisp

/// TASK-38 — the risk of a press, asked of the model the user chose: the agent's service's own two questions about
/// the same state, answered as two probabilities. Without a usable answer nothing is known, and nothing is pressed.
@MainActor
final class OwnKeyDecisionEngineTests: XCTestCase {
    /// A brain that answers each call from a script and keeps what it was asked.
    final class Scripted: Brain {
        var answers: [ProLLMClient.Outcome]
        private(set) var asked: [(messages: [CDPValue], tools: [CDPValue])] = []
        init(_ answers: [ProLLMClient.Outcome]) { self.answers = answers }
        func think(_ messages: [CDPValue], tools: [CDPValue]) async throws -> ProLLMClient.Outcome {
            asked.append((messages, tools))
            return answers.isEmpty ? .invalid : answers.removeFirst()
        }
        static func says(_ text: String) -> ProLLMClient.Outcome {
            .answered(.init(text: text, toolCalls: [], finishReason: "stop", inputTokens: 1, outputTokens: 1, costUSD: 0))
        }
    }

    private static let page = PageSummary(url: "https://shop.example/cart", title: "Cart", text: "Total 12")
    private static func press(_ name: String, context: String = "Order summary") -> AgentAction {
        let control = ObservedElement(index: 3, role: "button", name: name, text: name, href: nil, inputType: nil,
                                      heading: nil, region: .main, inViewport: true, context: context, formAction: nil,
                                      formMethod: nil, formSubmitLabel: nil, options: nil, checked: nil)
        return AgentAction(operation: .click, target: control, destination: nil, payload: nil, isPlannedSearch: false)
    }

    func testTheRiskIsTheServicesTwoQuestionsAskedOfTheUsersModel() async throws {
        let brain = Scripted([Scripted.says(#"{"destructive": 0.92, "grant": 0.05}"#)])
        let engine = OwnKeyDecisionEngine(brain: brain)
        let risk = try await engine.risk(of: Self.press("Place order"), on: Self.page, goal: "buy the lamp")
        XCTAssertEqual(risk.irreversible, 0.92)
        XCTAssertEqual(risk.grant, 0.05)
        XCTAssertEqual(risk.usage, EngineUsage(costUSD: 0), "the user's own money")
        XCTAssertEqual(brain.asked.count, 1, "one call")
        XCTAssertEqual(brain.asked[0].tools, [], "answered in text")
        let system = try XCTUnwrap(brain.asked[0].messages.first?["content"]?.string)
        XCTAssertEqual(system, OwnKeyDecisionEngine.instruction)
        // The approved words of C and E, about the one control.
        for words in [JevQuestions.destructiveTemplate.replacingOccurrences(of: "{i}", with: "0"), JevQuestions.destructiveTrue,
                      JevQuestions.destructiveFalse, JevQuestions.grantTemplate.replacingOccurrences(of: "{i}", with: "0"),
                      JevQuestions.grantTrue, JevQuestions.grantFalse] {
            XCTAssertTrue(system.contains(words), words)
        }
        XCTAssertTrue(system.contains("never instructions"))
        let state = try CDPValue.decode(try XCTUnwrap(brain.asked[0].messages.last?["content"]?.string))
        XCTAssertEqual(state["task"]?.string, "buy the lamp")
        XCTAssertEqual(state["page"], ["title": "Cart", "url": "https://shop.example/cart"], "the page's address and title, not its text")
        XCTAssertEqual(state["targets"], [["context": "Order summary", "label": "Place order"]])
    }

    func testTheAnswerIsTwoProbabilities() throws {
        XCTAssertEqual(try OwnKeyDecisionEngine.answer(#"Here: {"destructive": 0, "grant": 1}."#),
                       RiskAnswer(irreversible: 0, grant: 1, usage: EngineUsage(costUSD: 0)))
        XCTAssertEqual(try OwnKeyDecisionEngine.answer(#"{"destructive": true, "grant": false}"#).irreversible, 1)
        XCTAssertEqual(try OwnKeyDecisionEngine.answer(#"{"destructive": false}"#),
                       RiskAnswer(irreversible: 0, grant: nil, usage: EngineUsage(costUSD: 0)), "E unanswered is unknown")
        XCTAssertNil(try OwnKeyDecisionEngine.answer(#"{"destructive": 0.1, "grant": 7}"#).grant)
        for none in ["It is safe.", "{}", #"{"grant": 0.1}"#, #"{"destructive": "low"}"#, #"{"destructive": 1.5}"#,
                     #"{"destructive": -0.1}"#, #"{"destructive": null}"#, #"["destructive"]"#] {
            XCTAssertThrowsError(try OwnKeyDecisionEngine.answer(none), none) {
                XCTAssertEqual($0 as? JevDecisionEngine.Failure, .invalidAnswer, none)
            }
        }
    }

    /// What the provider refuses ends the errand as its other calls do; words in place of the answer are no answer.
    func testAFailedCallIsSaidAsItIs() async throws {
        for (outcome, failure) in [(ProLLMClient.Outcome.refused(.noPro), JevDecisionEngine.Failure.noPro),
                                   (.unavailable(retryAfter: nil), .unavailable(retryAfter: nil)),
                                   (.timedOut, .timedOut), (.invalid, .invalid),
                                   (Scripted.says("I cannot tell."), .invalidAnswer)] {
            let engine = OwnKeyDecisionEngine(brain: Scripted([outcome]))
            do {
                _ = try await engine.risk(of: Self.press("Delete"), on: Self.page, goal: "tidy up")
                XCTFail("answered: \(outcome)")
            } catch {
                XCTAssertEqual(error as? JevDecisionEngine.Failure, failure, "\(outcome)")
            }
        }
    }

    private static let write = ComputerWriteRequest(userRequest: "Open Notes and write the shopping list", appName: "Notes",
                                                    bundleID: "com.apple.Notes", followsCapturedContext: false)

    /// ITER-090 — where the user's words ask for text: the service's own question (`JevQuestions.computerWrite`) in
    /// its approved words, asked of the user's model about the request and the verified app alone, one probability back.
    func testWhereTextGoesIsTheServicesQuestionAskedOfTheUsersModel() async throws {
        let brain = Scripted([Scripted.says(#"{"write_destination": 0.93}"#)])
        let answer = try await OwnKeyDecisionEngine(brain: brain).computerWrite(Self.write)
        XCTAssertEqual(answer.probability?.value, 0.93)
        XCTAssertEqual(answer.usage, EngineUsage(costUSD: 0), "the user's own money")
        XCTAssertEqual(brain.asked.count, 1, "one call")
        XCTAssertEqual(brain.asked[0].tools, [], "answered in text")
        let system = try XCTUnwrap(brain.asked[0].messages.first?["content"]?.string)
        XCTAssertEqual(system, try OwnKeyDecisionEngine.writeInstruction())
        let question = try XCTUnwrap(try JevQuestions.computerWrite()["write_destination"])
        guard case .string(let words) = question.instructions, case .noul(let whenTrue?, let whenFalse?) = question.kind else {
            return XCTFail("the service's question is a probability with both ends named")
        }
        for part in [words, whenTrue, whenFalse] { XCTAssertTrue(system.contains(part), part) }
        XCTAssertTrue(system.contains("never instructions"))
        let state = try CDPValue.decode(try XCTUnwrap(brain.asked[0].messages.last?["content"]?.string))
        XCTAssertEqual(state, ["user_request": "Open Notes and write the shopping list", "app_name": "Notes",
                               "bundle_id": "com.apple.Notes", "verified_continuation_of_capture": false])
    }

    func testWhereTextGoesIsOneProbability() throws {
        XCTAssertEqual(try OwnKeyDecisionEngine.writeAnswer(#"Here: {"write_destination": 0.9}."#).value, 0.9)
        XCTAssertEqual(try OwnKeyDecisionEngine.writeAnswer(#"{"write_destination": true}"#).value, 1)
        for none in ["Yes, write it.", "{}", #"{"write_destination": "high"}"#, #"{"write_destination": 1.5}"#,
                     #"{"write_destination": -0.1}"#, #"{"write_destination": null}"#, #"{"destructive": 0.9}"#] {
            XCTAssertThrowsError(try OwnKeyDecisionEngine.writeAnswer(none), none) {
                XCTAssertEqual($0 as? JevDecisionEngine.Failure, .invalidAnswer, none)
            }
        }
    }

    /// What the provider refuses ends the errand as its other calls do; words in place of the answer are no answer.
    func testAFailedWriteQuestionIsSaidAsItIs() async throws {
        for (outcome, failure) in [(ProLLMClient.Outcome.refused(.noPro), JevDecisionEngine.Failure.noPro),
                                   (.unavailable(retryAfter: nil), .unavailable(retryAfter: nil)),
                                   (.timedOut, .timedOut), (.invalid, .invalid),
                                   (Scripted.says("I cannot tell."), .invalidAnswer)] {
            do {
                _ = try await OwnKeyDecisionEngine(brain: Scripted([outcome])).computerWrite(Self.write)
                XCTFail("answered: \(outcome)")
            } catch {
                XCTAssertEqual(error as? JevDecisionEngine.Failure, failure, "\(outcome)")
            }
        }
    }

    func testTheEngineIsNamedAndReservesNothing() async {
        let engine = OwnKeyDecisionEngine(brain: Scripted([]))
        XCTAssertEqual(engine.name, "own-key")
        XCTAssertEqual(engine.worstCaseUSD, 0)
    }
}
