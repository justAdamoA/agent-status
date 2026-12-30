import AgentStatusCore
import Foundation

var passed = 0
var failed = 0

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String, file: String = #file, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(label)] (\(file):\(line)): expected \(expected), got \(actual)\n", stderr)
    }
}

func assertNil<T>(_ actual: T?, _ label: String, file: String = #file, line: Int = #line) {
    if actual == nil {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(label)] (\(file):\(line)): expected nil, got \(actual!)\n", stderr)
    }
}

func encodeJSON(_ dict: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: dict)
}

let sampleEnv: [String: String] = [
    "TERM_PROGRAM": "iTerm.app",
    "__CFBundleIdentifier": "com.googlecode.iterm2",
    "ITERM_SESSION_ID": "w0t2p0:024413B9-A194-4507-A9DF-5B882B24159D",
]

// 1. Stop NO_TOOL_CALL -> done
do {
    let data = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "conversationId": "conv-1",
        "workspacePaths": ["/Users/me/projects/my-app"],
    ])
    let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
    assertEqual(req?.action, .set, "stop done action")
    assertEqual(req?.status, .done, "stop done status")
    assertEqual(req?.agent, "agy", "stop done agent")
    assertEqual(req?.project, "my-app", "stop done project")
    assertEqual(req?.conversationId, "conv-1", "stop done convId")
    assertEqual(req?.focus?.bundleId, "com.googlecode.iterm2", "stop done bundleId")
    assertEqual(req?.focus?.itermSessionId, "w0t2p0:024413B9-A194-4507-A9DF-5B882B24159D", "stop done itermSessionId")
}

// 2. Stop ERROR -> failed
do {
    let data = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "ERROR",
        "error": "Model API timeout",
        "conversationId": "conv-2",
        "cwd": "/Users/me/projects/api",
    ])
    let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
    assertEqual(req?.action, .set, "stop error action")
    assertEqual(req?.status, .failed, "stop error status")
    assertEqual(req?.detail, "Model API timeout", "stop error detail")
    assertEqual(req?.project, "api", "stop error project")
}

// 3. Stop MAX_INVOCATIONS -> failed
do {
    let data = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "MAX_INVOCATIONS",
        "conversationId": "conv-3",
    ])
    let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
    assertEqual(req?.status, .failed, "stop max invocations")
}

// 4. Stop USER_CANCELED -> clear
do {
    let data = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "USER_CANCELED",
        "conversationId": "conv-4",
    ])
    let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
    assertEqual(req?.action, .clear, "stop user canceled action")
    assertEqual(req?.conversationId, "conv-4", "stop user canceled convId")
}

// 5. Stop with transcript ending in question -> question
do {
    let tmp = URL(fileURLWithPath: "/tmp/agent-status-test-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let lines = """
        {"step_index":0,"type":"USER_INPUT","content":"Build it"}
        {"step_index":1,"type":"PLANNER_RESPONSE","content":"Done checking the repo. Should I use Swift or Python?"}
        """
    try! lines.write(to: tmp, atomically: true, encoding: .utf8)

    let data = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "conversationId": "conv-5",
        "transcriptPath": tmp.path,
    ])
    let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
    assertEqual(req?.status, .question, "stop transcript question")
}

// 6. Stop with statement transcript -> done with rich summary & lastUserInput subtitle
do {
    let tmp = URL(fileURLWithPath: "/tmp/agent-status-test-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let lines = """
        {"step_index":1,"type":"PLANNER_RESPONSE","content":"**All 12 unit tests** passed in [CoreTests.swift](file:///tmp/CoreTests.swift)."}
        """
    try! lines.write(to: tmp, atomically: true, encoding: .utf8)

    let data = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "conversationId": "conv-6",
        "lastUserInput": "Run the test suite please",
        "transcriptPath": tmp.path,
    ])
    let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
    assertEqual(req?.status, .done, "stop transcript statement")
    assertEqual(req?.subtitle, "Run the test suite please", "stop lastUserInput subtitle")
    assertEqual(req?.detail, "All 12 unit tests passed in CoreTests.swift.", "stop markdown-cleaned summary")
}

// 7. PreToolUse/PostToolUse on ask_question
do {
    let preData = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-7",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": [
            "name": "ask_question",
            "args": ["questions": [["question": "Which database do you want?"]]],
        ],
    ])
    let preReq = AgyHookProcessor.process(payloadData: preData, env: sampleEnv)
    assertEqual(preReq?.action, .set, "ask_question pre action")
    assertEqual(preReq?.status, .question, "ask_question pre status")
    assertEqual(preReq?.detail, "Which database do you want?", "ask_question detail")

    let postData = encodeJSON([
        "hookEventName": "PostToolUse",
        "conversationId": "conv-7",
        "toolCall": ["name": "ask_question", "args": [:]],
    ])
    let postReq = AgyHookProcessor.process(payloadData: postData, env: sampleEnv)
    assertEqual(postReq?.action, .clear, "ask_question post action")
    assertEqual(postReq?.status, .question, "ask_question post status")
}

// 8. BypassSandbox run_command vs normal run_command
do {
    let normalData = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-8",
        "toolCall": ["name": "run_command", "args": ["CommandLine": "swift test", "BypassSandbox": false]],
    ])
    assertNil(AgyHookProcessor.process(payloadData: normalData, env: sampleEnv), "normal run_command ignored")

    let bypassData = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-8",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "run_command", "args": ["BypassSandbox": true, "toolSummary": "Install jq"]],
    ])
    let req = AgyHookProcessor.process(payloadData: bypassData, env: sampleEnv)
    assertEqual(req?.status, .approval, "bypass run_command approval")
    assertEqual(req?.detail, "Install jq", "bypass run_command detail")
    assertEqual(req?.delaySeconds, 25.0, "bypass run_command debounced 25s")

    let postBypass = encodeJSON([
        "hookEventName": "PostToolUse",
        "conversationId": "conv-8",
        "toolCall": ["name": "run_command", "args": ["BypassSandbox": true]],
    ])
    let postReq = AgyHookProcessor.process(payloadData: postBypass, env: sampleEnv)
    assertEqual(postReq?.action, .clear, "bypass post clear")
    assertEqual(postReq?.status, .approval, "bypass post status")
}

// 9. write_file outside workspace & RequestFeedback
do {
    let insideData = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "write_file", "args": ["Path": "/Users/me/app/src/main.swift"]],
    ])
    assertNil(AgyHookProcessor.process(payloadData: insideData, env: sampleEnv), "inside write_file ignored")

    let outsideData = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "write_file", "args": ["Path": "/Users/me/.gemini/config/hooks.json"]],
    ])
    let outReq = AgyHookProcessor.process(payloadData: outsideData, env: sampleEnv)
    assertEqual(outReq?.status, .approval, "outside write_file approval")
    assertEqual(outReq?.delaySeconds, 2.0, "outside write_file debounced 2s")

    let feedbackData = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9",
        "workspacePaths": ["/Users/me/app"],
        "artifactDirectoryPath": "/Users/me/.gemini/brain/123",
        "toolCall": [
            "name": "write_file",
            "args": [
                "Path": "/Users/me/.gemini/brain/123/plan.md",
                "ArtifactMetadata": ["RequestFeedback": true],
            ],
        ],
    ])
    let fbReq = AgyHookProcessor.process(payloadData: feedbackData, env: sampleEnv)
    assertEqual(fbReq?.status, .approval, "artifact feedback approval")
    assertNil(fbReq?.delaySeconds, "artifact feedback is immediate")

    // 9b. read_file / edit_file on protected workspace paths (.git/, .env*) and outside workspace
    let normalRead = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/README.md"]],
    ])
    assertNil(AgyHookProcessor.process(payloadData: normalRead, env: sampleEnv), "normal workspace read_file ignored")

    let envExampleRead = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/.env.example"]],
    ])
    assertNil(AgyHookProcessor.process(payloadData: envExampleRead, env: sampleEnv), ".env.example read_file ignored")

    let gitConfigRead = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/.git/config"]],
    ])
    let gitReadReq = AgyHookProcessor.process(payloadData: gitConfigRead, env: sampleEnv)
    assertEqual(gitReadReq?.status, .approval, ".git/config read_file approval")
    assertEqual(gitReadReq?.detail, "File access: .git/config", ".git/config read_file detail")
    assertEqual(gitReadReq?.delaySeconds, 2.0, ".git/config read_file debounced 2s")

    let gitConfigPost = encodeJSON([
        "hookEventName": "PostToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/.git/config"]],
    ])
    let gitPostReq = AgyHookProcessor.process(payloadData: gitConfigPost, env: sampleEnv)
    assertEqual(gitPostReq?.action, .clear, ".git/config read_file post clear")
    assertEqual(gitPostReq?.status, .approval, ".git/config read_file post status")

    let outsideRead = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/.gitconfig"]],
    ])
    let outReadReq = AgyHookProcessor.process(payloadData: outsideRead, env: sampleEnv)
    assertEqual(outReadReq?.status, .approval, "outside read_file approval")
    assertEqual(outReadReq?.detail, "Read outside workspace: .gitconfig", "outside read_file detail")
    assertEqual(outReadReq?.delaySeconds, 2.0, "outside read_file debounced 2s")

    let envRead = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/.env.local"]],
    ])
    let envReadReq = AgyHookProcessor.process(payloadData: envRead, env: sampleEnv)
    assertEqual(envReadReq?.status, .approval, ".env.local read_file approval")
    assertEqual(envReadReq?.detail, "File access: .env.local", ".env.local read_file detail")
    assertEqual(envReadReq?.delaySeconds, 2.0, ".env.local read_file debounced 2s")

    let gitEdit = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9b",
        "workspacePaths": ["/Users/me/app"],
        "toolCall": ["name": "edit_file", "args": ["Path": "/Users/me/app/.git/config"]],
    ])
    let gitEditReq = AgyHookProcessor.process(payloadData: gitEdit, env: sampleEnv)
    assertEqual(gitEditReq?.status, .approval, ".git/config edit_file approval")
    assertEqual(gitEditReq?.detail, "Edit protected file: .git/config", ".git/config edit_file detail")
    assertEqual(gitEditReq?.delaySeconds, 2.0, ".git/config edit_file debounced 2s")

    // 9c. Symlinked workspace: realpath vs symlink path (existing & new files) and escaping symlink
    let symBase = FileManager.default.temporaryDirectory.appendingPathComponent(
        "agent-status-sym-\(UUID().uuidString)")
    let realWs = symBase.appendingPathComponent("real-ws")
    let linkWs = symBase.appendingPathComponent("link-ws")
    let outsideDir = symBase.appendingPathComponent("outside")
    try! FileManager.default.createDirectory(at: realWs, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    let existingInWs = realWs.appendingPathComponent("README.md")
    try! "hi".write(to: existingInWs, atomically: true, encoding: .utf8)
    let outsideFile = outsideDir.appendingPathComponent("secret.txt")
    try! "nope".write(to: outsideFile, atomically: true, encoding: .utf8)
    try! FileManager.default.createSymbolicLink(at: linkWs, withDestinationURL: realWs)
    let escapeLink = realWs.appendingPathComponent("escape.txt")
    try! FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)
    defer { try? FileManager.default.removeItem(at: symBase) }

    // Workspace reported as symlink, tool arg as realpath
    let symWsRealArg = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9c",
        "workspacePaths": [linkWs.path],
        "toolCall": ["name": "read_file", "args": ["Path": existingInWs.path]],
    ])
    assertNil(
        AgyHookProcessor.process(payloadData: symWsRealArg, env: sampleEnv),
        "symlinked workspace matches realpath tool arg")

    // Workspace reported as realpath, tool arg as new (not-yet-created) file under symlink
    let realWsSymNewFile = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9c",
        "workspacePaths": [realWs.path],
        "toolCall": ["name": "write_file", "args": ["Path": linkWs.appendingPathComponent("sub/new.swift").path]],
    ])
    assertNil(
        AgyHookProcessor.process(payloadData: realWsSymNewFile, env: sampleEnv),
        "new file under symlinked workspace matches realpath workspace")

    // Symlink inside workspace pointing outside workspace still triggers approval
    let escapingRead = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "conv-9c",
        "workspacePaths": [realWs.path],
        "toolCall": ["name": "read_file", "args": ["Path": escapeLink.path]],
    ])
    let escapingReq = AgyHookProcessor.process(payloadData: escapingRead, env: sampleEnv)
    assertEqual(escapingReq?.status, .approval, "symlink escaping workspace triggers approval")
    assertEqual(escapingReq?.delaySeconds, 2.0, "symlink escaping workspace debounced 2s")
}

// 10. PreInvocation starts/refreshes working state
do {
    let turnStart = encodeJSON([
        "hookEventName": "PreInvocation",
        "invocationNum": 0,
        "conversationId": "conv-10",
        "workspacePaths": ["/Users/me/app"],
    ])
    let req0 = AgyHookProcessor.process(payloadData: turnStart, env: sampleEnv)
    assertEqual(req0?.action, .workingStart, "preInvocation 0 starts working")
    assertEqual(req0?.agent, "agy", "preInvocation 0 agent")
    assertEqual(req0?.project, "app", "preInvocation 0 project")
    assertEqual(req0?.conversationId, "conv-10", "preInvocation 0 convId")

    let midTurn = encodeJSON([
        "hookEventName": "PreInvocation",
        "invocationNum": 3,
        "conversationId": "conv-10",
        "workspacePaths": ["/Users/me/app"],
    ])
    let req3 = AgyHookProcessor.process(payloadData: midTurn, env: sampleEnv)
    assertEqual(req3?.action, .workingStart, "preInvocation 3 refreshes working")
    assertEqual(req3?.conversationId, "conv-10", "preInvocation 3 convId")
}

// 10b. Stop with fullyIdle: false is ignored for normal completion (background task/subagent still running)
do {
    let notIdle = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "fullyIdle": false,
        "conversationId": "conv-10b",
        "rootConversationId": "conv-10b",
        "workspacePaths": ["/Users/me/app"],
    ])
    assertNil(AgyHookProcessor.process(payloadData: notIdle, env: sampleEnv), "stop fullyIdle false ignored")

    let idleNow = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "fullyIdle": true,
        "conversationId": "conv-10b",
        "rootConversationId": "conv-10b",
        "workspacePaths": ["/Users/me/app"],
    ])
    let doneReq = AgyHookProcessor.process(payloadData: idleNow, env: sampleEnv)
    assertEqual(doneReq?.action, .set, "stop fullyIdle true action")
    assertEqual(doneReq?.status, .done, "stop fullyIdle true status")

    let errorWhileNotIdle = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "ERROR",
        "error": "Background crash",
        "fullyIdle": false,
        "conversationId": "conv-10b",
        "rootConversationId": "conv-10b",
    ])
    let errReq = AgyHookProcessor.process(payloadData: errorWhileNotIdle, env: sampleEnv)
    assertEqual(errReq?.status, .failed, "stop error still fires when fullyIdle false")
}

// 10c. Subagent events (conversationId != rootConversationId) are ignored
do {
    let subPreInv = encodeJSON([
        "hookEventName": "PreInvocation",
        "invocationNum": 0,
        "conversationId": "sub-1",
        "rootConversationId": "root-1",
        "workspacePaths": ["/Users/me/app"],
    ])
    assertNil(AgyHookProcessor.process(payloadData: subPreInv, env: sampleEnv), "subagent PreInvocation ignored")

    let subStop = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "fullyIdle": true,
        "conversationId": "sub-1",
        "rootConversationId": "root-1",
        "workspacePaths": ["/Users/me/app"],
    ])
    assertNil(AgyHookProcessor.process(payloadData: subStop, env: sampleEnv), "subagent Stop ignored")

    let subQuestion = encodeJSON([
        "hookEventName": "PreToolUse",
        "conversationId": "sub-1",
        "rootConversationId": "root-1",
        "toolCall": [
            "name": "ask_question",
            "args": ["questions": [["question": "Subagent question?"]]],
        ],
    ])
    assertNil(AgyHookProcessor.process(payloadData: subQuestion, env: sampleEnv), "subagent PreToolUse ignored")

    let rootStop = encodeJSON([
        "hookEventName": "Stop",
        "terminationReason": "NO_TOOL_CALL",
        "fullyIdle": true,
        "conversationId": "root-1",
        "rootConversationId": "root-1",
        "workspacePaths": ["/Users/me/app"],
    ])
    let rootReq = AgyHookProcessor.process(payloadData: rootStop, env: sampleEnv)
    assertEqual(rootReq?.status, .done, "root Stop with matching rootConversationId still emits done")
}

// 11. FocusTarget TERM_PROGRAM fallback
do {
    let target = FocusTarget.fromEnvironment(["TERM_PROGRAM": "ghostty", "TMUX_PANE": "%4"])
    assertEqual(target.bundleId, "com.mitchellh.ghostty", "ghostty bundle fallback")
    assertEqual(target.tmuxPane, "%4", "tmux pane")
}

// 12–14. Codex real event envelopes and root lifecycle
func codexEvent(
    _ name: String, turn: String = "turn-a", tool: String? = nil, call: String? = nil,
    input: [String: Any] = [:], prompt: String? = nil, time: Double = 10, extra: [String: Any] = [:]
) -> CodexEvent {
    var json: [String: Any] = ["hook_event_name": name, "session_id": "codex-1", "turn_id": turn, "tool_input": input]
    if let tool { json["tool_name"] = tool }
    if let call { json["tool_use_id"] = call }
    if let prompt { json["prompt"] = prompt }
    for (key, value) in extra { json[key] = value }
    return CodexEvent(json: json, timestamp: time)
}

do {
    let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/codex-capture.json")
    let fixture = try! JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
    let events = fixture["hook_events"] as! [[String: Any]]
    let requests = events.compactMap {
        CodexHookProcessor.process(payloadData: encodeJSON($0["payload"] as! [String: Any]), env: sampleEnv)
    }
    assertEqual(requests.count, 120, "all captured Codex events decode")
    assertEqual(
        requests.filter { $0.codexEvent?.name == "Stop" && $0.action == .ping }.count, 11,
        "Stop is context, not an independent completion")
    assertEqual(
        requests.filter { $0.codexEvent?.name == "Interrupt" && $0.action == .clear }.count, 3,
        "all captured interrupts clear")
    assertEqual(requests.filter { $0.status == .approval }.count, 2, "two real permission requests")
    assertEqual(requests.filter { $0.status == .question }.count, 1, "actual async question tool raises question")
    assertEqual(requests.first?.focus?.bundleId, "com.googlecode.iterm2", "Codex retains focus environment")

    let scenarios = fixture["scenario_index"] as! [[String: Any]]
    let rollouts = fixture["rollouts"] as! [[String: Any]]
    let replayCases: [(String, LightStatus?, LightStatus?)] = [
        ("normal_no_tools", nil, .done),
        ("permission_allow_once", .approval, .done),
        ("permission_denied", .approval, nil),
        ("structured_question_async_answer_typed", .question, .done),
        ("final_text_question", nil, .question),
        ("interactive_invalid_model_failure", nil, .failed),
        ("recoverable_tool_exit", nil, .done),
    ]
    for (name, expectedPause, expectedResult) in replayCases {
        let scenario = scenarios.first { $0["name"] as? String == name }!
        let sessionId = scenario["session_id"] as! String
        let turnId = scenario["turn_id"] as! String
        let captured = events.filter {
            let payload = $0["payload"] as! [String: Any]
            return payload["session_id"] as? String == sessionId && payload["turn_id"] as? String == turnId
        }
        var replay = CodexSessionState()
        var lights: [LightStatus] = []
        // Preserve captured append order; rollout outcome delivery follows the hook sequence.
        for (index, record) in captured.enumerated() {
            let event = CodexEvent(json: record["payload"] as! [String: Any], timestamp: Double(index + 1))
            if case .light(let status, _) = replay.apply(event) { lights.append(status) }
        }
        assertEqual(
            lights, expectedPause.map { [$0] } ?? [], "capture replay \(name): only real waits before root outcome")
        if expectedResult == .done || expectedResult == .failed {
            assertEqual(replay.display, .working, "capture replay \(name): no premature finish")
        }
        let rollout = rollouts.first { ($0["metadata"] as! [String: Any])["id"] as? String == sessionId }!
        let outcomes = (rollout["records"] as! [[String: Any]]).compactMap(CodexRolloutReader.outcome)
            .filter { $0.turnId == turnId }
        assertEqual(outcomes.count, 1, "capture replay \(name): one captured root outcome")
        for outcome in outcomes { _ = replay.apply(outcome) }
        if let expectedResult {
            if case .light(let status, _) = replay.display {
                assertEqual(status, expectedResult, "capture replay \(name): final light")
            } else {
                assertEqual(false, true, "capture replay \(name): expected final light")
            }
        } else {
            assertEqual(replay.display, .clear, "capture replay deny stays cleared")
        }
        assertNil(replay.apply(outcomes[0]), "capture replay \(name): duplicate outcome stays silent")
    }

    let question = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "PreToolUse", "session_id": "cx", "turn_id": "t",
            "tool_name": "request_user_input_async",
            "tool_use_id": "q", "tool_input": ["questions": [["title": "Pick one?", "options": ["Alpha", "Beta"]]]],
        ]), env: sampleEnv)
    assertEqual(question?.detail, "Pick one?", "Codex uses captured question title field")
    let stop = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "Stop", "session_id": "cx", "turn_id": "t",
            "last_assistant_message": "Ready.\nShould I continue?",
            "workspace_roots": ["/tmp/work"],
        ]), env: sampleEnv)
    assertEqual(stop?.codexEvent?.replyIsQuestion, true, "Stop preserves final-question classification")
    assertNil(stop?.status, "Stop does not emit Done prematurely")
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let roundTrip = try! decoder.decode(IPCRequest.self, from: encoder.encode(question!))
    assertEqual(roundTrip.codexEvent?.questions.first?.options, ["Alpha", "Beta"], "Codex IPC metadata round-trip")
    let legacy = try! decoder.decode(IPCRequest.self, from: Data("{\"action\":\"ping\"}".utf8))
    assertNil(legacy.codexEvent, "legacy IPC remains compatible")

    for invalid in ["", " "] {
        assertNil(
            CodexHookProcessor.process(
                payloadData: encodeJSON([
                    "hook_event_name": "Stop", "session_id": invalid, "turn_id": "t",
                ])), "blank Codex session is ignored")
    }
    assertNil(CodexHookProcessor.process(payloadData: Data("not json".utf8)), "Codex malformed JSON")
    assertNil(
        CodexHookProcessor.process(payloadData: encodeJSON(["hook_event_name": "Stop", "session_id": "cx"])),
        "Codex missing turn is ignored")
    assertNil(
        CodexHookProcessor.process(
            payloadData: encodeJSON([
                "hook_event_name": "PreToolUse", "session_id": "cx", "turn_id": "t", "review_only": true,
            ])), "recorded review does not start execution")
    assertNil(
        CodexHookProcessor.process(
            payloadData: encodeJSON([
                "hook_event_name": "PostToolUse", "session_id": "cx", "turn_id": "child", "agent_id": "child",
            ])), "child tool completion cannot control parent")
    assertNil(
        CodexHookProcessor.process(
            payloadData: encodeJSON([
                "hook_event_name": "SubagentStop", "session_id": "cx", "turn_id": "child",
            ])), "child stop is not parent completion")

    var state = CodexSessionState()
    assertEqual(state.apply(codexEvent("UserPromptSubmit")), .working, "Codex prompt begins working")
    assertNil(state.apply(codexEvent("Stop", extra: ["last_assistant_message": "Done."])), "Stop awaits root record")
    assertEqual(
        state.apply(CodexTurnOutcome(turnId: "turn-a", reply: "Done.")), .light(.done, "Done."), "root completion done")
    assertNil(state.apply(CodexTurnOutcome(turnId: "turn-a", reply: "Done.")), "duplicate outcome is silent")
    assertNil(state.apply(codexEvent("PostToolUse")), "late tool cannot resurrect working")
    assertEqual(state.apply(codexEvent("UserPromptSubmit", turn: "turn-b", time: 20)), .working, "new root starts work")
    assertNil(
        state.apply(CodexTurnOutcome(turnId: "turn-a", error: "old failure")), "old outcome cannot overwrite new turn")
    assertNil(state.apply(codexEvent("UserPromptSubmit", turn: "turn-a", time: 5)), "old prompt cannot roll state back")
}

// 15. WorkingSession startedAt decoding and duration formatting
do {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    assertEqual(WorkingSession.formatDuration(from: base, to: base), "0:00", "duration 0s")
    assertEqual(WorkingSession.formatDuration(from: base, to: base.addingTimeInterval(9)), "0:09", "duration 9s")
    assertEqual(WorkingSession.formatDuration(from: base, to: base.addingTimeInterval(158)), "2:38", "duration 2m38s")
    assertEqual(WorkingSession.formatDuration(from: base, to: base.addingTimeInterval(664)), "11:04", "duration 11m04s")
    assertEqual(
        WorkingSession.formatDuration(from: base, to: base.addingTimeInterval(3909)), "1:05:09", "duration 1h05m09s")
    assertEqual(
        WorkingSession.formatDuration(from: base.addingTimeInterval(10), to: base), "0:00",
        "duration negative clamps to 0")

    let session = WorkingSession(
        id: "s1",
        agent: "agy",
        project: "agent-status",
        startedAt: base,
        updatedAt: base.addingTimeInterval(120)
    )
    assertEqual(
        session.formattedDuration(now: base.addingTimeInterval(664)), "11:04",
        "session formattedDuration uses startedAt")

    // Legacy JSON without startedAt falls back to updatedAt
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let legacyJSON = """
        {"id":"s2","agent":"codex","project":"api","updatedAt":"2026-01-01T00:05:00Z"}
        """.data(using: .utf8)!
    let decoded = try! decoder.decode(WorkingSession.self, from: legacyJSON)
    assertEqual(decoded.startedAt, decoded.updatedAt, "legacy WorkingSession startedAt defaults to updatedAt")
}

// 16. SessionFileParser — Claude Code JSONL
do {
    let now = Date(timeIntervalSince1970: 1_700_000_500)
    let tmp = URL(fileURLWithPath: "/tmp/claude-session-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }

    // User turn -> working
    let workingLines = """
        {"type":"user","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"user","content":"Fix the bug"}}
        """
    try! workingLines.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        .working(agent: "claude", project: "demo-app", sessionId: "claude-1", updatedAt: now),
        "claude passive working on user message"
    )

    // Assistant tool_use -> working
    let toolLines =
        workingLines + "\n" + """
            {"type":"assistant","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}
            """
    try! toolLines.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        .working(agent: "claude", project: "demo-app", sessionId: "claude-1", updatedAt: now),
        "claude passive working on tool_use"
    )

    // Assistant end_turn -> done
    let doneLines =
        toolLines + "\n" + """
            {"type":"assistant","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"All tests pass now."}]}}
            """
    try! doneLines.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        .finished(
            status: .done, agent: "claude", project: "demo-app", sessionId: "claude-1", detail: "All tests pass now.",
            updatedAt: now),
        "claude passive done on end_turn"
    )

    // Assistant question -> question
    let qLines =
        doneLines + "\n" + """
            {"type":"assistant","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Should I deploy this now?"}]}}
            """
    try! qLines.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        .finished(
            status: .question, agent: "claude", project: "demo-app", sessionId: "claude-1",
            detail: "Should I deploy this now?", updatedAt: now),
        "claude passive question"
    )

    // Assistant max_tokens -> failed
    let failLines =
        qLines + "\n" + """
            {"type":"assistant","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":"Truncated"}]}}
            """
    try! failLines.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        .finished(
            status: .failed, agent: "claude", project: "demo-app", sessionId: "claude-1", detail: "Max tokens reached",
            updatedAt: now),
        "claude passive failed on max_tokens"
    )

    // Local slash command (/model) in a fresh session -> nil (must not trigger Working)
    let localCmdLines = """
        {"type":"user","isMeta":true,"sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"user","content":"<local-command-caveat>The command below was run directly in Claude Code.</local-command-caveat>"}}
        {"type":"user","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"user","content":"<command-name>/model</command-name>\\n<command-message>model</command-message>"}}
        {"type":"user","sessionId":"claude-1","cwd":"/Users/me/projects/demo-app","message":{"role":"user","content":"<local-command-stdout>Set model to Sonnet 5.5</local-command-stdout>"}}
        """
    try! localCmdLines.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        nil,
        "claude passive ignores local slash commands like /model"
    )

    // Local slash command after a finished turn keeps the finished state instead of flipping to Working
    let doneThenLocalCmd = doneLines + "\n" + localCmdLines
    try! doneThenLocalCmd.write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now),
        .finished(
            status: .done, agent: "claude", project: "demo-app", sessionId: "claude-1", detail: "All tests pass now.",
            updatedAt: now),
        "claude passive ignores local slash command after finished turn"
    )
}

// 17. Codex rollout regressions: large header, real boundaries, failure, and partial records
do {
    let now = Date(timeIntervalSince1970: 1_700_000_600)
    let tmp = URL(fileURLWithPath: "/tmp/codex-rollout-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let metadata: [String: Any] = [
        "type": "session_meta",
        "payload": [
            "id": "codex-passive-1", "cwd": "/tmp/backend", "source": "cli",
            "base_instructions": String(repeating: "x", count: 22_457),
        ],
    ]
    let started: [String: Any] = ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]]
    let commentary: [String: Any] = [
        "type": "response_item",
        "payload": [
            "type": "message", "role": "assistant",
            "phase": "commentary", "content": [["type": "output_text", "text": "I am checking the code."]],
        ],
    ]
    func write(_ records: [[String: Any]], partial: Data = Data()) {
        var data = Data()
        for record in records {
            data.append(encodeJSON(record))
            data.append(0x0A)
        }
        data.append(partial)
        try! data.write(to: tmp, options: .atomic)
    }
    write([metadata, started, commentary])
    assertEqual(CodexRolloutReader.metadata(at: tmp)?.sessionId, "codex-passive-1", "large metadata retains raw ID")
    assertEqual(CodexRolloutReader.metadata(at: tmp)?.cwd, "/tmp/backend", "large metadata retains cwd")
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now),
        .working(agent: "codex", project: "backend", sessionId: "codex-passive-1", updatedAt: now),
        "real commentary cannot produce Done")
    var final = commentary
    final["payload"] = [
        "type": "message", "role": "assistant", "phase": "final_answer",
        "content": [["type": "output_text", "text": "Build succeeded."]],
    ]
    write([metadata, started, final])
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now),
        .working(agent: "codex", project: "backend", sessionId: "codex-passive-1", updatedAt: now),
        "final-answer message still awaits task_complete")
    let complete: [String: Any] = [
        "type": "event_msg",
        "payload": [
            "type": "task_complete", "turn_id": "t1",
            "last_agent_message": "Build succeeded.", "error": NSNull(),
        ],
    ]
    write([metadata, started, final, complete])
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now),
        .finished(
            status: .done, agent: "codex", project: "backend", sessionId: "codex-passive-1",
            detail: "Build succeeded.", updatedAt: now), "verified completion is Done")
    let question: [String: Any] = [
        "type": "event_msg",
        "payload": [
            "type": "task_complete", "turn_id": "t1",
            "last_agent_message": "Should I deploy this?",
        ],
    ]
    write([metadata, started, question])
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now),
        .finished(
            status: .question, agent: "codex", project: "backend", sessionId: "codex-passive-1",
            detail: "Should I deploy this?", updatedAt: now), "verified final question")
    let failure: [String: Any] = [
        "type": "event_msg",
        "payload": [
            "type": "task_complete", "turn_id": "t1",
            "error": [
                "message": "{\"error\":{\"code\":\"invalid_model\",\"message\":\"Bad model\"}}",
                "codex_error_info": "other",
            ],
        ],
    ]
    write([metadata, started, failure])
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now),
        .finished(
            status: .failed, agent: "codex", project: "backend", sessionId: "codex-passive-1",
            detail: "Bad model", updatedAt: now), "task_complete.error is Failed, never Done")
    let abort: [String: Any] = [
        "type": "event_msg", "payload": ["type": "turn_aborted", "turn_id": "t1", "reason": "interrupted"],
    ]
    let late: [String: Any] = [
        "type": "event_msg",
        "payload": [
            "type": "item_completed", "turn_id": "t1",
            "item": ["type": "CommandExecution", "status": "completed", "exit_code": 0],
        ],
    ]
    write([metadata, started, abort, late])
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now), .cleared(sessionId: "codex-passive-1"),
        "late background item cannot revive aborted turn")
    let next: [String: Any] = ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]]
    write([metadata, complete, next], partial: Data("{\"type\":\"response_item\"".utf8))
    assertNil(CodexRolloutReader.latestOutcome(at: tmp, turnId: "t1"), "new root boundary blocks older outcome")
    assertEqual(
        CodexRolloutReader.passiveState(at: tmp, modifiedAt: now),
        .working(agent: "codex", project: "backend", sessionId: "codex-passive-1", updatedAt: now),
        "partial write preserves new working boundary")
    write([metadata, complete], partial: Data([0xF0, 0x9F]))
    assertEqual(
        CodexRolloutReader.latestOutcome(at: tmp, turnId: "t1")?.reply, "Build succeeded.",
        "partial UTF8 tail does not discard complete outcome")
    write([metadata, complete])
    assertEqual(
        JSONLines.tailRecords(at: tmp, limit: encodeJSON(complete).count + 1).count, 1,
        "tail beginning exactly at a record boundary retains the record")
    assertNil(CodexRolloutReader.metadata(at: tmp, limit: 4096), "insufficient metadata does not invent an ID")
    write([started, complete])
    assertNil(CodexRolloutReader.passiveState(at: tmp, modifiedAt: now), "missing metadata has no filename fallback")
    var execMetadata = metadata
    execMetadata["payload"] = ["id": "exec-1", "cwd": "/tmp/backend", "source": "exec"]
    write([execMetadata, complete])
    assertNil(CodexRolloutReader.passiveState(at: tmp, modifiedAt: now), "exec excluded from passive status")
    write([metadata], partial: encodeJSON(complete))
    assertNil(CodexRolloutReader.latestOutcome(at: tmp, turnId: "t1"), "non-newline record is not committed")
    try! Data().write(to: tmp)
    assertNil(CodexRolloutReader.passiveState(at: tmp, modifiedAt: now), "empty Codex rollout ignored")
}

// 18. SessionFileParser — Claude edge cases (meta, streaming, empty end_turn, long detail, sessionId)
do {
    let now = Date(timeIntervalSince1970: 1_700_000_700)
    let tmp = URL(fileURLWithPath: "/tmp/claude-edge-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Streaming assistant (stop_reason nil) -> working, isMeta user skipped
    let streamLines = """
        {"type":"user","isMeta":true,"sessionId":"c-edge","message":{"role":"user","content":"ignored"}}
        {"type":"assistant","sessionId":"c-edge","message":{"role":"assistant","content":"partial..."}}
        """
    try! streamLines.write(to: tmp, atomically: true, encoding: .utf8)
    let streaming = SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now)
    assertEqual(streaming?.sessionId, "c-edge", "PassiveSessionState.sessionId for working")
    assertEqual(
        streaming,
        .working(agent: "claude", project: "tmp", sessionId: "c-edge", updatedAt: now),
        "claude streaming assistant -> working"
    )

    // end_turn with empty text -> done with fallback detail
    let emptyEnd = """
        {"type":"assistant","sessionId":"c-edge","message":{"role":"assistant","stop_reason":"end_turn","content":[]}}
        """
    try! emptyEnd.write(to: tmp, atomically: true, encoding: .utf8)
    let emptyDone = SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now)
    assertEqual(emptyDone?.sessionId, "c-edge", "PassiveSessionState.sessionId for empty end_turn")
    assertEqual(
        emptyDone,
        .finished(
            status: .done, agent: "claude", project: "tmp", sessionId: "c-edge", detail: "Turn finished", updatedAt: now
        ),
        "claude empty end_turn -> done fallback"
    )
    assertEqual(
        PassiveSessionState.cleared(sessionId: "c-clr").sessionId, "c-clr", "PassiveSessionState.sessionId for cleared")

    // Long detail gets truncated with ellipsis
    let longText = String(repeating: "a", count: 160)
    let longEnd = """
        {"type":"assistant","sessionId":"c-edge","cwd":"/Users/me/proj","message":{"role":"assistant","stop_reason":"end_turn","content":"\(longText)"}}
        """
    try! longEnd.write(to: tmp, atomically: true, encoding: .utf8)
    let finished = SessionFileParser.parseClaudeSession(fileURL: tmp, modifiedAt: now)
    assertEqual(finished?.sessionId, "c-edge", "PassiveSessionState.sessionId for finished")
    if case .finished(_, _, _, _, let detail, _) = finished {
        assertEqual(detail?.count, 120, "claude long detail truncated to 120 chars")
        assertEqual(detail?.hasSuffix("…"), true, "claude truncated detail ends with ellipsis")
    } else {
        assertEqual(true, false, "expected finished state for long claude message")
    }
}

// 19. Models — LightStatus metadata, FocusTarget terminal mappings, StatusEvent & IPCResponse
do {
    assertEqual(LightStatus.done.id, "done", "LightStatus.done.id")
    assertEqual(LightStatus.done.label, "Done", "LightStatus.done.label")
    assertEqual(LightStatus.done.emoji, "🟢", "LightStatus.done.emoji")
    assertEqual(LightStatus.failed.label, "Failed", "LightStatus.failed.label")
    assertEqual(LightStatus.failed.emoji, "🔴", "LightStatus.failed.emoji")
    assertEqual(LightStatus.question.label, "Question", "LightStatus.question.label")
    assertEqual(LightStatus.question.emoji, "🔵", "LightStatus.question.emoji")
    assertEqual(LightStatus.approval.label, "Approval", "LightStatus.approval.label")
    assertEqual(LightStatus.approval.emoji, "🟡", "LightStatus.approval.emoji")

    let expectedBundles: [(String, String?)] = [
        ("iTerm.app", "com.googlecode.iterm2"),
        ("Apple_Terminal", "com.apple.Terminal"),
        ("ghostty", "com.mitchellh.ghostty"),
        ("WarpTerminal", "dev.warp.Warp-Stable"),
        ("WezTerm", "com.github.wez.wezterm"),
        ("vscode", "com.microsoft.VSCode"),
        ("cursor", "com.todesktop.230313mzl4w4u92"),
        ("kitty", "net.kovidgoyal.kitty"),
        ("Alacritty", "org.alacritty"),
        ("zed", "dev.zed.Zed"),
        ("unknown-term", nil),
    ]
    for (tp, expected) in expectedBundles {
        assertEqual(FocusTarget.bundleId(forTermProgram: tp), expected, "bundleId for \(tp)")
    }
    assertNil(FocusTarget.bundleId(forTermProgram: nil), "bundleId for nil")

    let event = StatusEvent(
        id: "evt-1",
        status: .done,
        agent: "agy",
        project: "agent-status",
        subtitle: "Prompt",
        detail: "All good",
        conversationId: "c1",
        focus: FocusTarget(bundleId: "com.googlecode.iterm2"),
        timestamp: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let encoded = try! encoder.encode(IPCResponse(ok: true, message: "ok", active: ["done": [event]], working: []))
    let decoded = try! decoder.decode(IPCResponse.self, from: encoded)
    assertEqual(decoded.ok, true, "IPCResponse round-trip ok")
    assertEqual(decoded.active?["done"]?.first, event, "StatusEvent round-trip equality")
}

// 20. Codex pauses, retries, interruption, and bounded metadata
do {
    let qInput: [String: Any] = ["questions": [["title": "Pick one?", "options": ["Alpha", "Beta"]]]]
    var state = CodexSessionState()
    _ = state.apply(codexEvent("UserPromptSubmit", time: 1))
    assertEqual(
        state.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q", input: qInput)),
        .light(.question, "Pick one?"), "async question pauses")
    assertNil(
        state.apply(
            codexEvent(
                "PostToolUse", tool: "request_user_input_async", call: "q", input: qInput,
                extra: ["tool_response": "{\"accepted\":true}"])), "accepted result is not an answer")
    assertNil(
        state.apply(codexEvent("PostToolUse", tool: "clocksleep", call: "other")), "unrelated result keeps Question")
    assertNil(
        state.apply(codexEvent("UserPromptSubmit", prompt: "How do I choose?", time: 11)),
        "clarification keeps Question")
    assertEqual(
        state.apply(codexEvent("UserPromptSubmit", prompt: "Alpha", time: 12)), .working, "typed option resumes")
    assertEqual(
        state.apply(CodexTurnOutcome(turnId: "turn-a", reply: "CAPTURE_QUESTION_OK")),
        .light(.done, "CAPTURE_QUESTION_OK"), "typed-answer root completion Done")

    var ambiguousAnswer = CodexSessionState()
    _ = ambiguousAnswer.apply(codexEvent("UserPromptSubmit"))
    for call in ["q1", "q2"] {
        _ = ambiguousAnswer.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: call, input: qInput))
    }
    assertNil(
        ambiguousAnswer.apply(codexEvent("UserPromptSubmit", prompt: "Alpha")), "ambiguous answer resolves no questions"
    )
    assertEqual(ambiguousAnswer.display, .light(.question, "Pick one?"), "ambiguous answer keeps Question")
    assertNil(
        ambiguousAnswer.apply(CodexTurnOutcome(turnId: "turn-a", reply: "Finished.")),
        "ambiguous answer cannot permit Done")

    var separateAnswers = CodexSessionState()
    _ = separateAnswers.apply(codexEvent("UserPromptSubmit"))
    _ = separateAnswers.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q1", input: qInput))
    let otherQuestion: [String: Any] = ["questions": [["title": "Choose another?", "options": ["Gamma", "Delta"]]]]
    _ = separateAnswers.apply(
        codexEvent("PreToolUse", tool: "request_user_input_async", call: "q2", input: otherQuestion))
    assertNil(
        separateAnswers.apply(codexEvent("UserPromptSubmit", prompt: "Gamma")),
        "unique answer leaves other question pending")
    assertEqual(
        separateAnswers.apply(codexEvent("UserPromptSubmit", prompt: "Alpha")), .working,
        "both unique answers resume work")

    var groupedAnswer = CodexSessionState()
    _ = groupedAnswer.apply(codexEvent("UserPromptSubmit"))
    _ = groupedAnswer.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q1", input: qInput))
    let grouped: [String: Any] = [
        "questions": (qInput["questions"] as! [[String: Any]]) + (otherQuestion["questions"] as! [[String: Any]])
    ]
    _ = groupedAnswer.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q2", input: grouped))
    assertNil(
        groupedAnswer.apply(codexEvent("UserPromptSubmit", prompt: "Alpha")),
        "multi-question group also makes answer ambiguous")
    assertEqual(groupedAnswer.display, .light(.question, "Pick one?"), "ambiguous group preserves first question")

    var longTurn = CodexSessionState()
    _ = longTurn.apply(codexEvent("UserPromptSubmit"))
    for i in 0..<520 {
        let call = "completed-\(i)"
        _ = longTurn.apply(codexEvent("PreToolUse", tool: "Bash", call: call))
        _ = longTurn.apply(codexEvent("PostToolUse", tool: "Bash", call: call))
    }
    assertEqual(
        longTurn.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q", input: qInput)),
        .light(.question, "Pick one?"), "question works after more than 512 completed calls")
    assertNil(
        longTurn.apply(codexEvent("PostToolUse", tool: "request_user_input_async", call: "q", input: qInput)),
        "long-turn question acceptance remains pending")
    assertEqual(
        longTurn.apply(codexEvent("UserPromptSubmit", prompt: "Alpha")), .working, "long-turn typed answer resumes")
    assertEqual(
        longTurn.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q", input: qInput)), .working,
        "duplicate completed call cannot reopen answered question")

    var fullTools = CodexSessionState()
    _ = fullTools.apply(codexEvent("UserPromptSubmit"))
    for i in 0..<512 { _ = fullTools.apply(codexEvent("PreToolUse", tool: "Bash", call: "pending-\(i)")) }
    assertEqual(
        fullTools.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q", input: qInput)),
        .light(.question, "Pick one?"), "question registration independent of tool capacity")

    var paused = CodexSessionState()
    _ = paused.apply(codexEvent("UserPromptSubmit"))
    _ = paused.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q", input: qInput))
    assertNil(
        paused.apply(CodexTurnOutcome(turnId: "turn-a", reply: "Waiting.")),
        "unanswered question remains, no false Done")
    assertEqual(paused.display, .light(.question, "Pick one?"), "terminal pending question preserved")
    assertEqual(
        paused.apply(codexEvent("UserPromptSubmit", turn: "next", time: 20)), .working,
        "new turn clears pending question")

    var approval = CodexSessionState()
    _ = approval.apply(codexEvent("UserPromptSubmit"))
    _ = approval.apply(codexEvent("PreToolUse", tool: "Bash", call: "a", input: ["command": "command-a"]))
    assertEqual(
        approval.apply(
            codexEvent("PermissionRequest", tool: "Bash", input: ["command": "command-a", "description": "approve"]),
            detail: "Approve A"),
        .light(.approval, "Approve A"), "real approval pauses")
    assertNil(
        approval.apply(
            codexEvent("PermissionRequest", tool: "Bash", input: ["command": "command-a"]), detail: "Approve A"),
        "duplicate approval does not alert again")
    assertNil(
        approval.apply(codexEvent("PreToolUse", tool: "Bash", call: "b", input: ["command": "command-b"])),
        "parallel tool cannot clear approval")
    assertNil(
        approval.apply(codexEvent("PostToolUse", tool: "Bash", call: "b", input: ["command": "command-b"])),
        "other completion cannot clear approval")
    assertEqual(
        approval.apply(codexEvent("PostToolUse", tool: "Bash", call: "a", input: ["command": "command-a"])),
        .working, "matching approval result resumes")

    // Codex 0.179.0 adds escalation metadata only to the Bash permission payload.
    for hasPreToolUse in [true, false] {
        var escalated = CodexSessionState()
        _ = escalated.apply(codexEvent("UserPromptSubmit"))
        if hasPreToolUse {
            _ = escalated.apply(codexEvent("PreToolUse", tool: "Bash", call: "a", input: ["command": "command-a"]))
        }
        let permission = codexEvent(
            "PermissionRequest", tool: "Bash",
            input: ["command": "command-a", "description": "approve", "sandbox_permissions": "require_escalated"])
        assertEqual(
            escalated.apply(permission, detail: "Approve A"), .light(.approval, "Approve A"),
            "escalated approval pauses with PreToolUse=\(hasPreToolUse)")
        assertNil(
            escalated.apply(permission, detail: "Approve A"),
            "duplicate escalated approval is silent with PreToolUse=\(hasPreToolUse)")
        _ = escalated.apply(codexEvent("PreToolUse", tool: "Bash", call: "b", input: ["command": "command-b"]))
        assertNil(
            escalated.apply(codexEvent("PostToolUse", tool: "Bash", call: "b", input: ["command": "command-b"])),
            "unrelated result preserves escalated approval with PreToolUse=\(hasPreToolUse)")
        assertEqual(
            escalated.apply(codexEvent("PostToolUse", tool: "Bash", call: "a", input: ["command": "command-a"])),
            .working, "escalated approval result resumes with PreToolUse=\(hasPreToolUse)")
        assertEqual(
            escalated.apply(codexEvent("PreModelRequest", extra: ["kind": "sampling"])), .working,
            "model activity stays Working after escalated approval with PreToolUse=\(hasPreToolUse)")
    }

    var identical = CodexSessionState()
    _ = identical.apply(codexEvent("UserPromptSubmit"))
    for call in ["a", "b"] {
        _ = identical.apply(codexEvent("PreToolUse", tool: "Bash", call: call, input: ["command": "same"]))
    }
    _ = identical.apply(
        codexEvent(
            "PermissionRequest", tool: "Bash", input: ["command": "same", "sandbox_permissions": "require_escalated"]),
        detail: "Approve")
    assertNil(
        identical.apply(codexEvent("PostToolUse", tool: "Bash", call: "a", input: ["command": "same"])),
        "ambiguous parallel permission held")
    assertEqual(
        identical.apply(codexEvent("PostToolUse", tool: "Bash", call: "b", input: ["command": "same"])), .working,
        "both ambiguous calls completed")

    var both = CodexSessionState()
    _ = both.apply(codexEvent("UserPromptSubmit"))
    _ = both.apply(codexEvent("PreToolUse", tool: "request_user_input_async", call: "q", input: qInput))
    _ = both.apply(codexEvent("PreToolUse", tool: "Bash", call: "a", input: ["command": "a"]))
    assertEqual(
        both.apply(
            codexEvent(
                "PermissionRequest", tool: "Bash", input: ["command": "a", "sandbox_permissions": "require_escalated"]),
            detail: "Approve"),
        .light(.approval, "Approve"), "approval takes precedence over question")
    assertEqual(
        both.apply(codexEvent("PostToolUse", tool: "Bash", call: "a", input: ["command": "a"])),
        .light(.question, "Pick one?"), "resolving approval reveals remaining Question")
    assertEqual(both.apply(codexEvent("Interrupt")), .clear, "deny/interrupt clears all pauses")
    assertNil(both.apply(codexEvent("PostToolUse", tool: "Bash", call: "a")), "late result after Interrupt ignored")
    assertNil(both.apply(CodexTurnOutcome(turnId: "turn-a", reply: "late")), "late completion after Interrupt ignored")

    var retry = CodexSessionState()
    _ = retry.apply(codexEvent("UserPromptSubmit"))
    assertEqual(
        retry.apply(
            codexEvent("PostModelRequest", extra: ["kind": "sampling", "status": "failed", "error": "retryable"])),
        .working, "failed attempt is not terminal Failed")
    _ = retry.apply(codexEvent("PostModelRequest", extra: ["kind": "sampling", "status": "completed"]))
    assertEqual(
        retry.apply(CodexTurnOutcome(turnId: "turn-a", reply: "Recovered.")), .light(.done, "Recovered."),
        "retry recovery Done")
    var failed = CodexSessionState()
    _ = failed.apply(codexEvent("UserPromptSubmit"))
    assertEqual(
        failed.apply(CodexTurnOutcome(turnId: "turn-a", error: "Bad model")), .light(.failed, "Bad model"),
        "verified terminal error Failed")
    assertEqual(failed.apply(codexEvent("SessionEnd", time: 20)), .clear, "normal exit clears terminal light")
    assertNil(
        failed.apply(codexEvent("UserPromptSubmit", turn: "late", time: 15)), "closed session ignores late prompt")

    var compact = CodexSessionState()
    assertNil(compact.apply(codexEvent("PreCompact", turn: "compact")), "idle compaction does not start Working")
    assertNil(
        compact.apply(codexEvent("PreModelRequest", turn: "compact", extra: ["kind": "foreground_compaction"])),
        "compaction model ignored")
    assertNil(compact.turnId, "compaction does not adopt root turn")
    _ = compact.apply(codexEvent("UserPromptSubmit"))
    assertNil(
        compact.apply(
            codexEvent(
                "PostModelRequest", turn: "compact", extra: ["kind": "foreground_compaction", "status": "completed"])),
        "working compaction does not finish user task")
    assertEqual(compact.turnId, "turn-a", "compaction preserves user turn")
    assertNil(compact.apply(codexEvent("PostToolUse", extra: ["agent_id": "child"])), "child event ignored")
    var resumed = CodexSessionState()
    _ = resumed.apply(codexEvent("SessionStart", time: 30))
    assertNil(
        resumed.apply(codexEvent("PreToolUse", turn: "stale", time: 20)), "reopened session ignores pre-start activity")
    _ = resumed.apply(codexEvent("PreToolUse", time: 40))
    assertNil(resumed.apply(codexEvent("SessionEnd", time: 35)), "older session end cannot clear newer activity")
    assertEqual(resumed.display, .working, "newer activity stays Working")
    assertNil(
        CodexHookProcessor.process(
            payloadData: encodeJSON([
                "hook_event_name": "PostModelRequest", "session_id": "parent", "thread_id": "child", "turn_id": "t",
                "kind": "sampling", "status": "completed",
            ])), "foreign thread model event cannot start parent Working")

    let plain = codexEvent("PreToolUse", tool: "Bash", input: ["command": "x"])
    let described = codexEvent("PermissionRequest", tool: "Bash", input: ["command": "x", "description": "reason"])
    assertEqual(plain.toolKey, described.toolKey, "permission description does not break correlation")
    assertEqual(
        plain.toolKey == codexEvent("PreToolUse", tool: "Bash", input: ["command": "y"]).toolKey, false,
        "different commands have distinct fingerprints")
    let huge = String(repeating: "😀", count: 1000)
    let bounded = codexEvent(
        "PreToolUse", tool: "request_user_input_async",
        input: [
            "questions":
                (0..<20).map { _ in ["title": huge, "options": Array(repeating: huge, count: 20)] }
        ], prompt: huge)
    assertEqual(bounded.questions.count, 4, "question metadata bounded")
    assertEqual(bounded.questions[0].options.count, 8, "option metadata bounded")
    assertEqual(try! JSONEncoder().encode(bounded).count < 65_536, true, "Codex envelope stays within socket limit")
}

// 21. AgyHookProcessor edge cases (invalid JSON, edit_file outside workspace, markdown/question helpers)
do {
    assertNil(AgyHookProcessor.process(payloadData: Data("bad".utf8), env: sampleEnv), "agy invalid JSON")
    assertNil(
        AgyHookProcessor.process(payloadData: encodeJSON(["hookEventName": "Unknown"]), env: sampleEnv),
        "agy unknown event")
    let cancelNoConv = AgyHookProcessor.process(
        payloadData: encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "USER_CANCELED",
            "workspacePaths": ["/Users/me/app"],
        ]), env: sampleEnv)
    assertEqual(cancelNoConv?.action, .clear, "agy user canceled without convId clears default key")
    assertEqual(cancelNoConv?.conversationId, "agy:app", "agy user canceled fallback key")

    let cancelPrefixed = AgyHookProcessor.process(
        payloadData: encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "EXECUTOR_TERMINATION_REASON_USER_CANCELED",
            "conversationId": "agy-c1",
        ]), env: sampleEnv)
    assertEqual(cancelPrefixed?.action, .clear, "agy prefixed USER_CANCELED clears")
    assertEqual(cancelPrefixed?.conversationId, "agy-c1", "agy prefixed USER_CANCELED convId")

    let cancelInterrupted = AgyHookProcessor.process(
        payloadData: encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "INTERRUPTED",
            "conversationId": "agy-c2",
        ]), env: sampleEnv)
    assertEqual(cancelInterrupted?.action, .clear, "agy INTERRUPTED clears")

    let editOutside = AgyHookProcessor.process(
        payloadData: encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "agy-e1",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": ["name": "edit_file", "args": ["Path": "/etc/hosts"]],
        ]), env: sampleEnv)
    assertEqual(editOutside?.status, .approval, "agy edit_file outside workspace approval")
    assertEqual(editOutside?.delaySeconds, 2.0, "agy edit_file outside workspace debounced")

    let runCmdFallback = AgyHookProcessor.process(
        payloadData: encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "agy-e2",
            "toolCall": [
                "name": "run_command", "args": ["BypassSandbox": true, "CommandLine": "brew install swiftlint"],
            ],
        ]), env: sampleEnv)
    assertEqual(runCmdFallback?.detail, "brew install swiftlint", "agy run_command CommandLine fallback")

    assertEqual(
        AgyHookProcessor.textEndsWithQuestion("Check https://example.com?foo=1"), false, "URL with ? is not a question")
    assertEqual(AgyHookProcessor.textEndsWithQuestion("Should we proceed?"), true, "plain question")
    assertEqual(AgyHookProcessor.textEndsWithQuestion("He asked “Should we proceed?”"), true, "curly-quoted question")
    assertNil(AgyHookProcessor.summarizeSingleLine("   \n  ", maxLength: 80), "blank string summarizes to nil")
}

// 22. IPCProtocol — socketPath, IPCClientError descriptions, pathTooLong & connectFailed
do {
    assertEqual(IPCConstants.socketPath.isEmpty, false, "IPCConstants.socketPath non-empty")
    let allErrors: [IPCClientError] = [
        .socketCreationFailed(EACCES),
        .pathTooLong,
        .connectFailed(ENOENT),
        .writeFailed(EPIPE),
        .readFailed(ETIMEDOUT),
        .invalidResponse,
    ]
    for err in allErrors {
        assertEqual((err.errorDescription ?? "").isEmpty, false, "IPCClientError description non-empty")
    }

    let tooLongClient = IPCClient(socketPath: "/tmp/" + String(repeating: "a", count: 200) + ".sock")
    do {
        _ = try tooLongClient.send(IPCRequest(action: .ping))
        assertEqual(true, false, "pathTooLong should throw")
    } catch IPCClientError.pathTooLong {
        passed += 1
    } catch {
        assertEqual(true, false, "expected pathTooLong, got \(error)")
    }

    let missingClient = IPCClient(socketPath: "/tmp/agent-status-nonexistent-\(UUID().uuidString).sock")
    do {
        _ = try missingClient.send(IPCRequest(action: .ping))
        assertEqual(true, false, "connectFailed should throw")
    } catch IPCClientError.connectFailed {
        passed += 1
    } catch {
        assertEqual(true, false, "expected connectFailed, got \(error)")
    }
}

// 23. ClaudeHookProcessor — event mapping (payload shapes captured from Claude Code 2.1.347)
do {
    let sid = "d9c8ed55-f98d-4326-8bd3-cd7dd02e1ce8"
    let claudeEnv = sampleEnv.merging([
        "CLAUDE_PROJECT_DIR": "/Users/me/projects/my-app", "CLAUDE_CODE_ENTRYPOINT": "cli",
    ]) { _, new in new }
    func claude(_ fields: [String: Any], env: [String: String] = claudeEnv) -> IPCRequest? {
        var payload: [String: Any] = ["session_id": sid, "cwd": "/Users/me/projects/my-app/sub"]
        payload.merge(fields) { _, new in new }
        return ClaudeHookProcessor.process(payloadData: encodeJSON(payload), env: env)
    }

    // UserPromptSubmit / PostToolUse -> working_start with the raw session id, stable project, focus
    for event in ["UserPromptSubmit", "PostToolUse"] {
        let req = claude(["hook_event_name": event, "prompt": "do it"])
        assertEqual(req?.action, .workingStart, "claude \(event) action")
        assertEqual(req?.agent, "claude", "claude \(event) agent")
        assertEqual(req?.project, "my-app", "claude \(event) project from CLAUDE_PROJECT_DIR over cwd")
        assertEqual(req?.conversationId, sid, "claude \(event) conversationId is the raw session_id")
        assertEqual(req?.focus?.bundleId, "com.googlecode.iterm2", "claude \(event) focus bundleId")
        assertEqual(req?.focus?.itermSessionId, "w0t2p0:024413B9-A194-4507-A9DF-5B882B24159D", "claude \(event) focus")
    }

    // Project falls back to cwd, then "claude"
    assertEqual(
        claude(["hook_event_name": "UserPromptSubmit"], env: sampleEnv)?.project, "sub",
        "claude project falls back to cwd")
    assertEqual(
        ClaudeHookProcessor.process(
            payloadData: encodeJSON(["hook_event_name": "UserPromptSubmit", "session_id": sid]), env: [:])?.project,
        "claude", "claude project default")

    // Non-interactive runs (claude -p reports sdk-cli) never touch the lights; interactive "cli" and unset do
    let sdkEnv = claudeEnv.merging(["CLAUDE_CODE_ENTRYPOINT": "sdk-cli"]) { _, new in new }
    assertNil(claude(["hook_event_name": "UserPromptSubmit"], env: sdkEnv), "claude sdk-cli ignored")
    assertNil(
        claude(["hook_event_name": "Stop", "last_assistant_message": "ok"], env: sdkEnv), "claude sdk-cli stop ignored")
    assertEqual(
        claude(["hook_event_name": "UserPromptSubmit"], env: sampleEnv)?.action, .workingStart, "claude no entrypoint")

    // PostToolUseFailure resumes working, but a user-interrupted tool does nothing (Interrupt clears the session)
    assertEqual(
        claude(["hook_event_name": "PostToolUseFailure", "is_interrupt": false])?.action, .workingStart,
        "claude tool failure keeps working")
    assertNil(
        claude(["hook_event_name": "PostToolUseFailure", "is_interrupt": true]), "claude interrupted tool ignored")

    // PermissionRequest -> immediate approval with a useful detail
    let perm = claude([
        "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "rm -rf node_modules"],
        "permission_suggestions": [["type": "setMode", "mode": "acceptEdits", "destination": "session"]],
    ])
    assertEqual(perm?.action, .set, "claude permission action")
    assertEqual(perm?.status, .approval, "claude permission status")
    assertEqual(perm?.detail, "rm -rf node_modules", "claude permission detail")
    assertNil(perm?.delaySeconds, "claude permission is immediate")
    let write = claude([
        "hook_event_name": "PermissionRequest", "tool_name": "Write",
        "tool_input": ["file_path": "/tmp/scratch/a.txt", "content": "two"],
    ])
    assertEqual(write?.status, .approval, "claude Write permission status")
    assertEqual(write?.detail, "Write: a.txt", "claude Write permission detail")
    assertEqual(
        claude(["hook_event_name": "PermissionRequest", "tool_name": "WebFetch"])?.detail, "Approve WebFetch",
        "claude permission tool-only detail")
    assertEqual(
        claude(["hook_event_name": "PermissionRequest"])?.detail, "Permission requested",
        "claude permission default detail")
    assertEqual(
        claude([
            "hook_event_name": "PermissionRequest", "tool_name": "Bash",
            "tool_input": ["command": String(repeating: "x", count: 200)],
        ])?
        .detail?.count, 80, "claude permission command truncated")

    // AskUserQuestion fires PermissionRequest too (and PreToolUse): it is a Question, never an Approval
    let askInput: [String: Any] = [
        "questions": [
            [
                "question": "Do you prefer red or blue?", "header": "Color", "multiSelect": false,
                "options": [
                    ["label": "Red", "description": "Choose red"], ["label": "Blue", "description": "Choose blue"],
                ],
            ]
        ]
    ]
    let ask = claude(["hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion", "tool_input": askInput])
    assertEqual(ask?.action, .set, "claude AskUserQuestion action")
    assertEqual(ask?.status, .question, "claude AskUserQuestion is a question, not an approval")
    assertEqual(ask?.detail, "Do you prefer red or blue?", "claude AskUserQuestion detail")
    assertNil(ask?.delaySeconds, "claude AskUserQuestion is immediate")
    assertEqual(
        claude(["hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion"])?.detail,
        "Waiting for your answer", "claude AskUserQuestion default detail")
    assertNil(
        claude(["hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "tool_input": askInput]),
        "claude PreToolUse never sets a light (PermissionRequest covers AskUserQuestion)")
    assertNil(claude(["hook_event_name": "PreToolUse", "tool_name": "Bash"]), "claude PreToolUse ignored")

    // Notification: only input-needed types raise Question; permission_prompt/idle_prompt are ignored (D2)
    let elicit = claude([
        "hook_event_name": "Notification", "notification_type": "elicitation_dialog", "message": "Server needs input",
    ])
    assertEqual(elicit?.status, .question, "claude elicitation status")
    assertEqual(elicit?.detail, "Server needs input", "claude elicitation detail")
    assertEqual(
        claude(["hook_event_name": "Notification", "notification_type": "agent_needs_input"])?.detail,
        "Waiting for your answer", "claude agent_needs_input default detail")
    for ignored in ["permission_prompt", "idle_prompt", "auth_success", "plugin_notification"] {
        assertNil(
            claude(["hook_event_name": "Notification", "notification_type": ignored, "message": "x"]),
            "claude notification \(ignored) ignored")
    }
    assertNil(claude(["hook_event_name": "Notification"]), "claude notification without type ignored")

    // Stop -> done / question, using last_assistant_message from the payload
    let done = claude([
        "hook_event_name": "Stop", "stop_hook_active": false,
        "last_assistant_message": "I've completed the refactoring.\nAll green.",
    ])
    assertEqual(done?.action, .set, "claude stop action")
    assertEqual(done?.status, .done, "claude stop done")
    assertEqual(done?.detail, "I've completed the refactoring.", "claude stop done detail")
    let question = claude(["hook_event_name": "Stop", "last_assistant_message": "Done.\nShould I commit?"])
    assertEqual(question?.status, .question, "claude stop question")
    assertEqual(question?.detail, "Done.", "claude stop question detail is the first line")
    assertEqual(
        claude(["hook_event_name": "Stop", "stop_hook_active": true, "last_assistant_message": "ok"])?.status, .done,
        "claude stop ignores stop_hook_active")
    let bare = claude(["hook_event_name": "Stop"])
    assertEqual(bare?.status, .done, "claude stop without message is done")
    assertEqual(bare?.detail, "Turn finished", "claude stop fallback detail")
    assertEqual(
        claude(["hook_event_name": "Stop", "last_assistant_message": "   "])?.detail, "Turn finished",
        "claude stop blank message fallback")

    // StopFailure -> failed with error type and details
    let authFail = claude([
        "hook_event_name": "StopFailure", "error": "authentication_failed",
        "last_assistant_message": "Not logged in · Please run /login",
    ])
    assertEqual(authFail?.status, .failed, "claude stopfailure status")
    assertEqual(
        authFail?.detail, "authentication failed: Not logged in · Please run /login", "claude stopfailure detail")
    assertEqual(
        claude([
            "hook_event_name": "StopFailure", "error": "rate_limit", "error_details": "429 Too Many Requests",
            "last_assistant_message": "API Error: Rate limit reached",
        ])?.detail, "rate limit: 429 Too Many Requests", "claude stopfailure prefers error_details")
    assertEqual(
        claude(["hook_event_name": "StopFailure", "error": "server_error"])?.detail, "server error",
        "claude stopfailure error only")
    assertEqual(
        claude(["hook_event_name": "StopFailure", "last_assistant_message": "API Error: boom"])?.detail,
        "API Error: boom", "claude stopfailure message only")
    assertEqual(claude(["hook_event_name": "StopFailure"])?.detail, "API error", "claude stopfailure default detail")
    assertEqual(
        claude(["hook_event_name": "StopFailure", "error_details": String(repeating: "x", count: 300)])?.detail?.count,
        120, "claude stopfailure detail truncated")

    // Interrupt (Esc) / SessionEnd (/exit) -> clear this session only: no status, so every light it owns goes
    for (event, extra) in [
        ("Interrupt", ["source": "user", "reason": "stop", "via": "terminal"]),
        ("SessionEnd", ["reason": "prompt_input_exit"]),
    ] {
        var fields: [String: Any] = ["hook_event_name": event]
        fields.merge(extra) { _, new in new }
        let req = claude(fields)
        assertEqual(req?.action, .clear, "claude \(event) clears")
        assertEqual(req?.conversationId, sid, "claude \(event) scoped to the session")
        assertNil(req?.status, "claude \(event) clears every light of the session")
    }

    // Events we do not map, bad payloads, and payloads without a session id never produce a request
    assertNil(
        claude(["hook_event_name": "SubagentStop", "last_assistant_message": "x"]), "claude SubagentStop ignored")
    assertNil(claude(["hook_event_name": "SessionStart", "source": "startup"]), "claude SessionStart ignored")
    assertNil(claude(["hook_event_name": "SomethingNew"]), "claude unknown event ignored")
    assertNil(claude(["hook_event_name": ""]), "claude missing event ignored")
    assertNil(claude(["hook_event_name": "Stop", "session_id": ""]), "claude empty session id ignored")
    assertNil(claude(["hook_event_name": "Stop", "session_id": "  "]), "claude blank session id ignored")
    assertNil(
        ClaudeHookProcessor.process(payloadData: encodeJSON(["hook_event_name": "Stop"]), env: claudeEnv),
        "claude missing session id ignored")
    assertNil(ClaudeHookProcessor.process(payloadData: Data("not json".utf8), env: claudeEnv), "claude invalid JSON")
    assertNil(ClaudeHookProcessor.process(payloadData: Data(), env: claudeEnv), "claude empty stdin")

    // Stop while finite background work is pending stays Working; endless work and questions do not
    func stop(_ extra: [String: Any]) -> IPCRequest? {
        var fields: [String: Any] = ["hook_event_name": "Stop", "last_assistant_message": "All done."]
        fields.merge(extra) { _, new in new }
        return claude(fields)
    }
    assertEqual(stop([:])?.status, .done, "claude Stop without background fields is Done")
    assertEqual(
        stop(["background_tasks": [], "session_crons": []])?.status, .done, "claude Stop with empty arrays is Done")
    for type in ["subagent", "workflow", "teammate"] {
        let held = stop(["background_tasks": [["id": "t1", "type": type, "status": "running"]]])
        assertEqual(held?.action, .workingStart, "claude Stop with pending \(type) stays working")
        assertEqual(held?.conversationId, sid, "claude Stop held back keeps the session id")
    }
    assertEqual(
        stop(["session_crons": [["id": "c1", "schedule": "5 9 * * *", "recurring": false]]])?.action, .workingStart,
        "claude Stop with one-shot wakeup stays working")
    assertEqual(
        stop(["background_tasks": [["id": "t1", "type": "shell", "status": "running", "command": "npm run dev"]]])?
            .status,
        .done, "claude Stop with only a shell task is Done")
    assertEqual(
        stop(["background_tasks": [["id": "t1", "type": "monitor", "status": "running"]]])?.status, .done,
        "claude Stop with only a monitor is Done")
    assertEqual(
        stop(["session_crons": [["id": "c1", "schedule": "*/5 * * * *", "recurring": true]]])?.status, .done,
        "claude Stop with only a recurring cron is Done")
    assertEqual(
        stop([
            "last_assistant_message": "Which one do you want?",
            "background_tasks": [["id": "t1", "type": "subagent", "status": "running"]],
        ])?.status,
        .question, "claude Stop question is never held back by pending work")

    // Events from inside a subagent carry agent_id but belong to the parent session
    let sub = claude(["hook_event_name": "PermissionRequest", "agent_id": "def456", "tool_name": "Bash"])
    assertEqual(sub?.conversationId, sid, "claude subagent event keeps the parent session")
    assertEqual(sub?.status, .approval, "claude subagent permission still needs the user")
}

// 24. CopilotHookProcessor — event mapping (payload shapes captured from Copilot CLI 1.0.129)
do {
    let sid = "2e10a5e6-47a2-4452-9a4a-f9cdeef01aa3"
    let copilotEnv = sampleEnv.merging([
        "COPILOT_CLI": "1", "COPILOT_LOADER_PID": "4242", "COPILOT_PROJECT_DIR": "/Users/me/projects/my-app",
    ]) { _, new in new }
    func copilot(
        _ event: String, _ fields: [String: Any] = [:], env: [String: String] = copilotEnv
    ) -> IPCRequest? {
        var payload: [String: Any] = [
            "sessionId": sid, "timestamp": 1_798_470_223_028, "cwd": "/Users/me/projects/my-app/sub",
        ]
        payload.merge(fields) { _, new in new }
        return CopilotHookProcessor.process(event: event, payloadData: encodeJSON(payload), env: env, pollSeconds: 0)
    }

    // Prompt and tool completion mark the session as working, with raw session id, stable project and focus
    for event in ["userPromptSubmitted", "postToolUse"] {
        let req = copilot(event, ["prompt": "do it"])
        assertEqual(req?.action, .workingStart, "copilot \(event) action")
        assertEqual(req?.agent, "copilot", "copilot \(event) agent")
        assertEqual(req?.project, "my-app", "copilot \(event) project from COPILOT_PROJECT_DIR over cwd")
        assertEqual(req?.conversationId, sid, "copilot \(event) conversationId is the raw sessionId")
        assertEqual(req?.focus?.bundleId, "com.googlecode.iterm2", "copilot \(event) focus bundleId")
    }
    assertEqual(
        copilot("userPromptSubmitted", env: ["COPILOT_CLI": "1", "COPILOT_LOADER_PID": "1"])?.project, "sub",
        "copilot project falls back to cwd")

    // Approval comes only from the permission_prompt notification (permissionRequest also fires unprompted)
    let run = copilot(
        "notification",
        [
            "notification_type": "permission_prompt", "title": "Permission needed",
            "message": "Run command: rm -rf build",
        ])
    assertEqual(run?.action, .set, "copilot approval action")
    assertEqual(run?.status, .approval, "copilot approval status")
    assertEqual(run?.detail, "rm -rf build", "copilot approval command detail")
    assertNil(run?.delaySeconds, "copilot approval is immediate")
    assertEqual(
        copilot("notification", ["notification_type": "permission_prompt", "message": "Edit file: /tmp/x/a.txt"])?
            .detail,
        "Edit: a.txt", "copilot approval file detail")
    assertEqual(
        copilot("notification", ["notification_type": "permission_prompt", "message": "Fetch https://example.com"])?
            .detail,
        "Fetch https://example.com", "copilot approval other detail")
    assertEqual(
        copilot("notification", ["notification_type": "permission_prompt"])?.detail, "Permission requested",
        "copilot approval blank detail")
    assertNil(
        copilot("notification", ["notification_type": "elicitation_dialog", "message": "Information requested"]),
        "copilot elicitation notification ignored (preToolUse ask_user owns the question light)")
    assertNil(copilot("notification", ["notification_type": "idle_prompt"]), "copilot other notification ignored")

    // ask_user -> Question with the message from the JSON-string tool args
    let args = #"{"message":"Which color?","requestedSchema":{"properties":{"color":{"type":"string"}}}}"#
    let ask = copilot("preToolUse", ["toolName": "ask_user", "toolArgs": args])
    assertEqual(ask?.status, .question, "copilot ask_user status")
    assertEqual(ask?.detail, "Which color?", "copilot ask_user detail")
    assertEqual(
        copilot("preToolUse", ["toolName": "ask_user", "toolArgs": "{}"])?.detail, "Waiting for your answer",
        "copilot ask_user fallback detail")
    assertNil(copilot("preToolUse", ["toolName": "bash", "toolArgs": "{}"]), "copilot other preToolUse ignored")

    // sessionEnd clears every light of this session only
    let end = copilot("sessionEnd", ["reason": "user_exit"])
    assertEqual(end?.action, .clear, "copilot sessionEnd clears")
    assertEqual(end?.conversationId, sid, "copilot sessionEnd session")
    assertNil(end?.status, "copilot sessionEnd clears every light of the session")

    // Subagent events share the parent's sessionId but must never touch the lights
    for event in ["userPromptSubmitted", "postToolUse", "agentStop"] {
        assertNil(copilot(event, ["agentId": "sub-1", "agentType": "explore"]), "copilot subagent \(event) ignored")
    }

    // `copilot -p` has no loader process: ignored inside Copilot's hook env, but plain env (tests, manual) works
    let printEnv = ["COPILOT_CLI": "1", "COPILOT_PROJECT_DIR": "/Users/me/projects/my-app"]
    assertNil(copilot("userPromptSubmitted", env: printEnv), "copilot -p ignored")
    assertNil(copilot("agentStop", env: printEnv), "copilot -p stop ignored")
    assertEqual(copilot("userPromptSubmitted", env: [:])?.action, .workingStart, "copilot without hook env works")

    // Unknown/unhooked events, bad payloads and missing session ids never produce a request
    for event in ["permissionRequest", "errorOccurred", "sessionStart", "subagentStop", "userPromptTransformed", ""] {
        assertNil(copilot(event), "copilot \(event) ignored")
    }
    assertNil(copilot("agentStop", ["sessionId": ""]), "copilot empty session id ignored")
    assertNil(
        CopilotHookProcessor.process(event: "postToolUse", payloadData: Data("not json".utf8), env: copilotEnv),
        "copilot invalid JSON")
    assertNil(CopilotHookProcessor.process(event: "postToolUse", payloadData: Data(), env: copilotEnv), "copilot empty")

    // agentStop reads the final assistant text from the transcript: Done, or Question when it ends in "?"
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func transcript(_ name: String, messages: [(text: String, at: String)]) -> String {
        let lines = messages.map { m -> String in
            let data = encodeJSON(["type": "assistant.message", "timestamp": m.at, "data": ["content": m.text]])
            return String(decoding: data, as: UTF8.self)
        }
        let path = dir.appendingPathComponent(name).path
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
    let stamp = "2026-12-28T15:03:43.100Z" // within a second of the payload's 1798470223028 ms stop time
    let done = copilot("agentStop", ["transcriptPath": transcript("done.jsonl", messages: [("All set.", stamp)])])
    assertEqual(done?.status, .done, "copilot agentStop done status")
    assertEqual(done?.detail, "All set.", "copilot agentStop done detail")
    let asked = copilot(
        "agentStop",
        ["transcriptPath": transcript("q.jsonl", messages: [("Working on it.\nWhich file should I use?", stamp)])])
    assertEqual(asked?.status, .question, "copilot agentStop question status")
    assertEqual(asked?.detail, "Which file should I use?", "copilot agentStop question detail")
    assertEqual(
        copilot("agentStop", ["transcriptPath": dir.appendingPathComponent("missing.jsonl").path])?.detail,
        "Turn finished", "copilot agentStop without transcript")
    assertEqual(copilot("agentStop")?.status, .done, "copilot agentStop without transcriptPath is Done")
    // A message from an earlier turn (not written near this stop) must not decide this turn
    let stale = copilot(
        "agentStop",
        ["transcriptPath": transcript("old.jsonl", messages: [("Old question?", "2026-12-28T14:00:00.000Z")])])
    assertEqual(stale?.status, .done, "copilot agentStop ignores a stale transcript message")
    assertEqual(stale?.detail, "Turn finished", "copilot agentStop stale detail")
}

// MARK: - Updater & Version tests

do {
    assertEqual(AgentStatusVersion.normalize("v0.4.0"), "0.4.0", "normalize strips leading v")
    assertEqual(AgentStatusVersion.normalize("V1.2.3"), "1.2.3", "normalize strips leading V")
    assertEqual(AgentStatusVersion.normalize(" 0.4.0 \n"), "0.4.0", "normalize trims whitespace")
    assertEqual(AgentStatusVersion.normalize("main"), "main", "normalize keeps branch names")
    assertEqual(AgentStatusVersion.normalize("vnext"), "vnext", "normalize keeps non-numeric v-prefix")

    assertEqual(AgentStatusVersion.parseSemver("v0.4.0"), [0, 4, 0], "parseSemver parses 3-part tag")
    assertEqual(AgentStatusVersion.parseSemver("1.2"), [1, 2, 0], "parseSemver pads 2-part version")
    assertNil(AgentStatusVersion.parseSemver("main"), "parseSemver returns nil for branch")
    assertNil(AgentStatusVersion.parseSemver("0.4.0-rc1"), "parseSemver returns nil for prerelease")

    assertEqual(AgentStatusVersion.compare("0.4.0", "0.5.0"), .orderedAscending, "0.4.0 < 0.5.0")
    assertEqual(AgentStatusVersion.compare("0.10.0", "0.9.9"), .orderedDescending, "0.10.0 > 0.9.9 numerically")
    assertEqual(AgentStatusVersion.compare("v0.4.0", "0.4.0"), .orderedSame, "v0.4.0 == 0.4.0")
    assertNil(AgentStatusVersion.compare("dev", "0.4.0"), "compare returns nil for non-semver")

    assertEqual(AgentStatusVersion.isUpToDate(current: "0.4.0", target: "v0.4.0"), true, "same version is up to date")
    assertEqual(
        AgentStatusVersion.isUpToDate(current: "0.5.0", target: "v0.4.0"), true, "newer local version is up to date")
    assertEqual(
        AgentStatusVersion.isUpToDate(current: "0.4.0", target: "v0.5.0"), false, "older local version needs update")
    assertEqual(AgentStatusVersion.isUpToDate(current: "dev", target: "v0.4.0"), false, "dev build is not up to date")
    assertEqual(
        AgentStatusVersion.isUpToDate(current: "0.4.0", target: "main"), false, "branch target is not up to date")

    assertEqual(AgentStatusVersion.display("0.4.0"), "v0.4.0", "display prefixes semver with v")
    assertEqual(AgentStatusVersion.display("v0.4.0"), "v0.4.0", "display does not double-prefix v")
    assertEqual(AgentStatusVersion.display("main"), "main", "display keeps branch names raw")

    assertEqual(
        AgentStatusVersion.current(
            appBundlePath: "/nonexistent/AgentStatus.app",
            environment: ["AGENT_STATUS_CURRENT_VERSION": "0.9.1"]
        ),
        "0.9.1",
        "current version respects AGENT_STATUS_CURRENT_VERSION override"
    )

    // Plist fallback when no env override or embedded plist is present
    let plistDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("agent-status-version-test-\(UUID().uuidString)")
    let contentsDir = plistDir.appendingPathComponent("Contents")
    try! FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: plistDir) }
    let plistBody = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>0.7.2</string></dict></plist>
        """
    try! plistBody.write(
        to: contentsDir.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8
    )
    assertEqual(
        AgentStatusVersion.current(appBundlePath: plistDir.path, environment: [:]),
        "0.7.2",
        "current version reads app bundle Info.plist fallback"
    )

    assertEqual(
        AgentStatusUpdater.extractTag(
            fromReleaseRedirectURL: "https://github.com/justadamoa/agent-status/releases/tag/v0.4.0\n"
        ),
        "v0.4.0",
        "extractTag parses redirect URL"
    )
    assertEqual(
        AgentStatusUpdater.extractTag(
            fromReleaseRedirectURL: "https://github.com/justadamoa/agent-status/releases/tag/v1.2.3?foo=bar"
        ),
        "v1.2.3",
        "extractTag strips query params"
    )
    assertNil(
        AgentStatusUpdater.extractTag(
            fromReleaseRedirectURL: "https://github.com/justadamoa/agent-status/releases"
        ),
        "extractTag returns nil when no releases exist"
    )
    assertEqual(
        AgentStatusUpdater.tarballURL(repo: "justadamoa/agent-status", ref: "v0.4.0"),
        "https://github.com/justadamoa/agent-status/archive/v0.4.0.tar.gz",
        "tarballURL formats archive URL"
    )
    assertEqual(AgentStatusUpdater.buildVersion(forRef: "v0.5.0"), "0.5.0", "buildVersion strips v from tag")
    assertEqual(AgentStatusUpdater.buildVersion(forRef: "main"), "main", "buildVersion keeps branch name")

    // Offline downloadAndInstall test using a local file:// tarball with a stub scripts/install.sh
    let workDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("agent-status-updater-test-\(UUID().uuidString)")
    let pkgRoot = workDir.appendingPathComponent("agent-status-0.5.0")
    let scriptsDir = pkgRoot.appendingPathComponent("scripts")
    let markerFile = workDir.appendingPathComponent("ran.txt")
    let tarball = workDir.appendingPathComponent("release.tar.gz")
    try! FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workDir) }

    let stubInstaller = """
        #!/usr/bin/env bash
        set -euo pipefail
        printf '%s|%s\\n' "${AGENT_STATUS_VERSION:-}" "$*" > "\(markerFile.path)"
        """
    let stubPath = scriptsDir.appendingPathComponent("install.sh")
    try! stubInstaller.write(to: stubPath, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubPath.path)

    let tarProc = Process()
    tarProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tarProc.arguments = ["-czf", tarball.path, "-C", workDir.path, "agent-status-0.5.0"]
    try! tarProc.run()
    tarProc.waitUntilExit()
    assertEqual(tarProc.terminationStatus, 0, "created local test tarball")

    let exitCode = try! AgentStatusUpdater.downloadAndInstall(
        ref: "v0.5.0",
        tarballURLOverride: tarball.absoluteString,
        installArgs: ["--no-hooks", "--no-launch"]
    )
    assertEqual(exitCode, 0, "downloadAndInstall runs stub installer cleanly")
    let recorded = (try? String(contentsOf: markerFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    assertEqual(recorded, "0.5.0|--no-hooks --no-launch", "downloadAndInstall propagates version and args")

    // Uninstall copies support dir to temp and runs scripts/uninstall.sh even if it deletes the app bundle
    let fakeApp = workDir.appendingPathComponent("FakeAgentStatus.app")
    let fakeSupportScripts = fakeApp.appendingPathComponent("Contents/Resources/support/scripts")
    let uninstallMarker = workDir.appendingPathComponent("uninstall.txt")
    try! FileManager.default.createDirectory(at: fakeSupportScripts, withIntermediateDirectories: true)
    let stubUninstall = """
        #!/usr/bin/env bash
        set -euo pipefail
        rm -rf "\(fakeApp.path)"
        printf '%s\\n' "$*" > "\(uninstallMarker.path)"
        """
    let stubUninstallPath = fakeSupportScripts.appendingPathComponent("uninstall.sh")
    try! stubUninstall.write(to: stubUninstallPath, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubUninstallPath.path)

    let uninstallCode = try! AgentStatusUpdater.uninstall(
        appBundlePath: fakeApp.path,
        arguments: ["--claude", "--pi"]
    )
    assertEqual(uninstallCode, 0, "uninstall runs bundled script cleanly")
    assertEqual(FileManager.default.fileExists(atPath: fakeApp.path), false, "uninstall can delete app bundle safely")
    let uninstallRecorded = (try? String(contentsOf: uninstallMarker, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    assertEqual(uninstallRecorded, "--claude --pi", "uninstall forwards flags to uninstall.sh")

    var missingError: UpdaterError?
    do {
        _ = try AgentStatusUpdater.uninstall(appBundlePath: "/nonexistent/AgentStatus.app")
    } catch let error as UpdaterError {
        missingError = error
    } catch {}
    assertEqual(
        missingError,
        .missingUninstallSupport("/nonexistent/AgentStatus.app"),
        "uninstall throws missingUninstallSupport when app bundle is absent"
    )

    // Homebrew installation detection (direct Cellar path, symlinked bin path, and standalone paths)
    let cellarBin = workDir.appendingPathComponent("opt/homebrew/Cellar/agent-status/0.6.0/bin/agent-status")
    let brewLink = workDir.appendingPathComponent("opt/homebrew/bin/agent-status")
    let localBin = workDir.appendingPathComponent("home/.local/bin/agent-status")
    try! FileManager.default.createDirectory(
        at: cellarBin.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(
        at: brewLink.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(
        at: localBin.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data().write(to: cellarBin)
    try! FileManager.default.createSymbolicLink(at: brewLink, withDestinationURL: cellarBin)
    try! Data().write(to: localBin)

    assertEqual(
        AgentStatusUpdater.isHomebrewManaged(executablePath: cellarBin.path, environment: [:]),
        true,
        "detects direct Cellar executable as Homebrew-managed"
    )
    assertEqual(
        AgentStatusUpdater.isHomebrewManaged(executablePath: brewLink.path, environment: [:]),
        true,
        "detects symlinked Homebrew bin executable via symlink resolution"
    )
    assertEqual(
        AgentStatusUpdater.isHomebrewManaged(executablePath: localBin.path, environment: [:]),
        false,
        "treats ~/.local/bin executable as standalone"
    )
    assertEqual(
        AgentStatusUpdater.isHomebrewManaged(
            executablePath: localBin.path,
            environment: ["AGENT_STATUS_EXECUTABLE_PATH": brewLink.path]
        ),
        true,
        "respects AGENT_STATUS_EXECUTABLE_PATH override"
    )
    let expectedBrewApp = cellarBin.resolvingSymlinksInPath().standardizedFileURL
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AgentStatus.app").path
    assertEqual(
        AgentStatusUpdater.homebrewAppBundlePath(executablePath: brewLink.path, environment: [:]),
        expectedBrewApp,
        "resolves sibling AgentStatus.app inside Homebrew Cellar"
    )
    assertNil(
        AgentStatusUpdater.homebrewAppBundlePath(executablePath: localBin.path, environment: [:]),
        "returns nil homebrewAppBundlePath for standalone binary"
    )
}

// Security hardening tests (Core): Fix 2 (safe regular file open) & Fix 4 (socket path fallback & peer UID)
do {
    // Fix 2: JSONLines.openRegularFile / CodexRolloutReader / JSONLines reject non-regular files without blocking
    let workDir = URL(fileURLWithPath: "/tmp/as-sec-core-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workDir) }

    let regular = workDir.appendingPathComponent("valid.jsonl")
    try! Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"s1\",\"source\":\"cli\"}}\n".utf8).write(to: regular)
    assertEqual(JSONLines.openRegularFile(at: regular) != nil, true, "openRegularFile accepts regular file")
    assertNil(JSONLines.openRegularFile(at: workDir), "openRegularFile rejects directory")
    assertNil(JSONLines.openRegularFile(at: URL(fileURLWithPath: "/dev/zero")), "openRegularFile rejects /dev/zero")

    let fifo = workDir.appendingPathComponent("pipe.jsonl")
    assertEqual(mkfifo(fifo.path, 0o600), 0, "created test FIFO")
    assertNil(JSONLines.openRegularFile(at: fifo), "openRegularFile rejects FIFO without blocking")
    assertNil(CodexRolloutReader.metadata(at: fifo), "CodexRolloutReader.metadata rejects FIFO without blocking")
    assertEqual(JSONLines.tailRecords(at: fifo, limit: 1024).isEmpty, true, "tailRecords rejects FIFO without blocking")

    // Fix 4: IPCConstants.resolveSocketPath prefers per-user temp dir over bare /tmp when home path is too long
    let normalHome = URL(fileURLWithPath: "/Users/alice")
    let tempDir = URL(fileURLWithPath: "/var/folders/xx/abc/T")
    assertEqual(
        IPCConstants.resolveSocketPath(env: [:], homeDirectory: normalHome, temporaryDirectory: tempDir, uid: 501),
        "/Users/alice/Library/Caches/AgentStatus/ipc.sock",
        "resolveSocketPath uses Caches when under sun_path limit"
    )
    assertEqual(
        IPCConstants.resolveSocketPath(
            env: ["AGENT_STATUS_SOCKET": "/custom/test.sock"],
            homeDirectory: normalHome,
            temporaryDirectory: tempDir,
            uid: 501
        ),
        "/custom/test.sock",
        "resolveSocketPath respects AGENT_STATUS_SOCKET override"
    )
    let longHome = URL(fileURLWithPath: "/Users/" + String(repeating: "a", count: 80))
    assertEqual(
        IPCConstants.resolveSocketPath(env: [:], homeDirectory: longHome, temporaryDirectory: tempDir, uid: 501),
        "/var/folders/xx/abc/T/agent-status-501/ipc.sock",
        "resolveSocketPath falls back to per-user temp dir instead of bare /tmp"
    )
    let longTemp = URL(fileURLWithPath: "/var/folders/" + String(repeating: "t", count: 85))
    assertEqual(
        IPCConstants.resolveSocketPath(env: [:], homeDirectory: longHome, temporaryDirectory: longTemp, uid: 501),
        "/tmp/agent-status-501/ipc.sock",
        "resolveSocketPath last-resort fallback uses per-user subdir under /tmp"
    )

    // Fix 4: UnixSocket.isSameEffectiveUser succeeds on connected local AF_UNIX socketpair
    var fds: [Int32] = [-1, -1]
    assertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0, "created AF_UNIX socketpair")
    defer {
        if fds[0] >= 0 { Darwin.close(fds[0]) }
        if fds[1] >= 0 { Darwin.close(fds[1]) }
    }
    assertEqual(UnixSocket.isSameEffectiveUser(fds[0]), true, "isSameEffectiveUser true for own socketpair end 0")
    assertEqual(UnixSocket.isSameEffectiveUser(fds[1]), true, "isSameEffectiveUser true for own socketpair end 1")
    assertEqual(UnixSocket.isSameEffectiveUser(-1), false, "isSameEffectiveUser false for invalid fd")
}

print("Tests complete: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
