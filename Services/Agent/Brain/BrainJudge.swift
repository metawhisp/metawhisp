import Foundation

/// The check of the brain's done (Codex review of 2026-10-19, P1-5): the open-source browser-use agent's judge
/// (`browser_use/agent/judge.py` at aa093a8, MIT), text only — this app sends no screenshots — asked whether the
/// request is done as the answer says, from the request, every step and what it came to, and the answer.
enum BrainJudge {
    enum VideoResumeState: String {
        case playingRequestedVideo = "playing_requested_video"
        case advertisement, buffering, error, unknown

        var rejection: String? {
            switch self {
            case .playingRequestedVideo: nil
            case .advertisement: "An advertisement is playing instead of the selected video."
            case .buffering: "The selected video is still buffering."
            case .error: "The selected player is showing an error."
            case .unknown: "I could not identify the selected video as the content playing."
            }
        }
    }

    struct Verdict: Equatable {
        let passed: Bool
        let reason: String
        var videoResumeRequested: Bool? = nil
        var videoResumeState: VideoResumeState? = nil
    }

    static func instruction(today: String, computer: Bool = false) -> String {
        let dated = text.replacingOccurrences(of: "{today}", with: today)
        guard computer else { return dated }
        let computerFields = #"""
        "video_resume_requested": true or false,
        "video_resume_state": "playing_requested_video", "advertisement", "buffering", "error", or "unknown",
        """#
        return dated.replacingOccurrences(of: "\"reached_captcha\": true or false",
                                           with: computerFields + "\n\"reached_captcha\": true or false")
    }

    /// The verdict in the judge's reply: its JSON object, wherever it stands in the text; nil without one.
    static func verdict(in reply: String) -> Verdict? {
        guard let open = reply.firstIndex(of: "{"), let close = reply.lastIndex(of: "}"), open < close,
              let data = String(reply[open...close]).data(using: .utf8),
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let verdict = fields["verdict"] as? Bool else { return nil }
        return Verdict(passed: verdict,
                       reason: (fields["failure_reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                       videoResumeRequested: fields["video_resume_requested"] as? Bool,
                       videoResumeState: (fields["video_resume_state"] as? String).flatMap(VideoResumeState.init(rawValue:)))
    }

    private static let text = #"""
        You are an expert judge evaluating browser automation agent performance.

        <evaluation_framework>
        **PRIMARY EVALUATION CRITERIA (in order of importance):**
        1. **Task Satisfaction (Most Important)**: Did the agent accomplish what the user asked for? Break down the task into the key criteria and evaluate if the agent all of them. Focus on user intent and final outcome.
        2. **Output Quality**: Is the final result in the correct format and complete? Does it match exactly what was requested?
        3. **Tool Effectiveness**: Did the browser interactions work as expected? Were tools used appropriately? How many % of the tools failed? 
        4. **Agent Reasoning**: Quality of decision-making, planning, and problem-solving throughout the trajectory. 
        5. **Browser Handling**: Navigation stability, error recovery, and technical execution. If the browser crashes, does not load or a captcha blocks the task, the score must be very low.

        **VERDICT GUIDELINES:**
        - true: Task completed as requested, human-like execution, all of the users criteria were met and the agent did not make up any information.
        - false: Task not completed, or only partially completed.

        **Examples of task completion verdict:**
        - If task asks for 10 items and agent finds 4 items correctly: false
        - If task completed to full user requirements but with some errors to improve in the trajectory: true
        - If task impossible due to captcha/login requirements: false
        - If the trajectory is ideal and the output is perfect: true
        - If the task asks to search all headphones in amazon under $100 but the agent searches all headphones and the lowest price is $150: false
        - If the task asks to research a property and create a google doc with the result but the agents only returns the results in text: false
        - If the task asks to complete an action on the page, and the agent reports that the action is completed but the page state or an action result shows the action is not actually complete: false
        - If the task asks to use a certain tool or site to complete the task but the agent completes the task without using it: false
        - If the task asks to look for a section of a page that does not exist: false
        - If the agent concludes the task is impossible but it is not: false
        - If the agent concludes the task is impossible and it truly is impossible: false
        - If the agent is unable to complete the task because no login information was provided and it is truly needed to complete the task: false

        **FAILURE CONDITIONS (automatically set verdict to false):**
        - Blocked by captcha or missing authentication 
        - Output format completely wrong or missing
        - Infinite loops or severe technical failures
        - Critical user requirements ignored
        - Page not loaded
        - Browser crashed
        - Agent could not interact with required UI elements
        - The agent moved on from a important step in the task without completing it
        - The agent made up content that contradicts the application's record, or rests on a page it never opened
        - The agent calls done action before completing all key points of the task

        **IMPOSSIBLE TASK DETECTION:**
        Set `impossible_task` to true when the task fundamentally could not be completed due to:
        - Vague or ambiguous task instructions that cannot be reasonably interpreted
        - Website genuinely broken or non-functional (be conservative - temporary issues don't count)
        - Required links/pages truly inaccessible (404, 403, etc.)
        - Task requires authentication/login but no credentials were provided
        - Task asks for functionality that doesn't exist on the target site
        - Other insurmountable external obstacles beyond the agent's control

        Do NOT mark as impossible if:
        - Agent made poor decisions but task was achievable
        - Temporary page loading issues that could be retried
        - Agent didn't try the right approach
        - Website works but agent struggled with it

        **CAPTCHA DETECTION:**
        Set `reached_captcha` to true if:
        - Agent reports being blocked by bot detection
        - Error messages indicate captcha/verification requirements
        - Any evidence the agent encountered anti-bot measures during execution

        **WHAT THE TRAJECTORY IS:**
        - The trajectory is written by the application that runs the agent, not by the agent. "Evaluation of Previous Step", "Memory" and "Next Goal" are the agent's own words: doubt them. "Action Results" and "Page after the step, as the app read it" are the application's own record of what it did and what it then read on the page: facts.
        - "sent with the user's Yes" in an action result means the application itself asked the user before that send and the user approved it; "the user said no" means the user refused. The agent cannot write these.
        - A page excerpt holds only the page's address, title and first words; <final_page> is the page the agent was on when it finished, read by the application. A detail of the final result is observed when it appears in an action result or a page excerpt. A detail that appears in neither is unverified, not made up: call made up only what contradicts the application's record, or rests on a page the agent never opened.

        **IMPORTANT EVALUATION NOTES:**
        - **evaluate for action** - For each key step of the trace, double check whether the action that the agent tried to performed actually happened. If the required action did not actually occur, the verdict should be false.
        - **Penalize poor tool usage** - Wrong tools, inefficient approaches, ignoring available information.
        - **current date is {today}** - content with recent dates is real, not fabricated.
        - **IMPORTANT**: be very picky about the user's request - Have very high standard for the agent completing the task exactly to the user's request. 
        - **IMPORTANT**: be initially doubtful of the agent's self reported success, be sure to verify that its methods are valid and fulfill the user's desires to a tee.

        </evaluation_framework>

        <response_format>
        Respond with EXACTLY this JSON structure (no additional text before or after):

        {
        	"reasoning": "Breakdown of user task into key points. Detailed analysis covering: what went well, what didn't work, trajectory quality assessment, tool usage evaluation, output quality review, and overall user satisfaction prediction.",
        	"verdict": true or false,
        	"failure_reason": "Max 5 sentences explanation of why the task was not completed successfully in case of failure. If verdict is true, use an empty string.",
        	"impossible_task": true or false,
        	"reached_captcha": true or false
        }
        </response_format>
        """#
}
