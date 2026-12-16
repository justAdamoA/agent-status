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
    assertEqual(req?.delaySeconds, 10.0, "bypass run_command debounced 10s")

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

// 12. Codex UserPromptSubmit & PostToolUse -> workingStart
do {
    let promptData = encodeJSON([
        "hook_event_name": "UserPromptSubmit",
        "session_id": "codex-1",
        "cwd": "/Users/me/projects/backend",
    ])
    let req = CodexHookProcessor.process(payloadData: promptData, env: sampleEnv)
    assertEqual(req?.action, .workingStart, "codex UserPromptSubmit starts working")
    assertEqual(req?.agent, "codex", "codex agent")
    assertEqual(req?.project, "backend", "codex project")
    assertEqual(req?.conversationId, "codex-1", "codex session_id")

    let postTool = encodeJSON([
        "hook_event_name": "PostToolUse",
        "session_id": "codex-1",
        "cwd": "/Users/me/projects/backend",
    ])
    let postReq = CodexHookProcessor.process(payloadData: postTool, env: sampleEnv)
    assertEqual(postReq?.action, .workingStart, "codex PostToolUse resumes working")
}

// 13. Codex PermissionRequest -> immediate approval
do {
    let permData = encodeJSON([
        "hook_event_name": "PermissionRequest",
        "session_id": "codex-2",
        "cwd": "/Users/me/projects/backend",
        "tool_name": "Bash",
        "tool_input": ["command": "npm publish"],
    ])
    let req = CodexHookProcessor.process(payloadData: permData, env: sampleEnv)
    assertEqual(req?.action, .set, "codex permission action")
    assertEqual(req?.status, .approval, "codex permission status")
    assertEqual(req?.detail, "npm publish", "codex permission detail")
    assertNil(req?.delaySeconds, "codex permission is immediate")
}

// 14. Codex Stop (done, question, failed, aborted)
do {
    let doneData = encodeJSON([
        "hook_event_name": "Stop",
        "session_id": "codex-3",
        "cwd": "/Users/me/projects/web",
        "last_assistant_message": "Refactored the login flow.",
    ])
    assertEqual(CodexHookProcessor.process(payloadData: doneData, env: sampleEnv)?.status, .done, "codex stop done")

    let questionData = encodeJSON([
        "hook_event_name": "Stop",
        "session_id": "codex-3",
        "cwd": "/Users/me/projects/web",
        "last_assistant_message": "Should I run the migrations too?",
    ])
    assertEqual(
        CodexHookProcessor.process(payloadData: questionData, env: sampleEnv)?.status, .question, "codex stop question")

    let errorData = encodeJSON([
        "hook_event_name": "Stop",
        "session_id": "codex-3",
        "stop_reason": "error",
        "error": "Rate limit exceeded",
    ])
    let errReq = CodexHookProcessor.process(payloadData: errorData, env: sampleEnv)
    assertEqual(errReq?.status, .failed, "codex stop failed")
    assertEqual(errReq?.detail, "Rate limit exceeded", "codex stop error detail")

    let abortData = encodeJSON([
        "hook_event_name": "Stop",
        "session_id": "codex-3",
        "stop_reason": "aborted",
    ])
    assertEqual(
        CodexHookProcessor.process(payloadData: abortData, env: sampleEnv)?.action, .clear, "codex stop aborted clears")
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
}

// 17. SessionFileParser — Codex CLI rollout JSONL
do {
    let now = Date(timeIntervalSince1970: 1_700_000_600)
    let tmp = URL(fileURLWithPath: "/tmp/rollout-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let meta = """
        {"type":"session_meta","payload":{"id":"codex-passive-1","cwd":"/Users/me/projects/backend"}}
        """

    // Working on user_message
    try!
        (meta + "\n" + """
            {"type":"event_msg","payload":{"type":"user_message","message":"Run tests"}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now),
        .working(agent: "codex", project: "backend", sessionId: "codex-passive-1", updatedAt: now),
        "codex passive working"
    )

    // Done on task_complete
    try!
        (meta + "\n" + """
            {"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Build succeeded."}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now),
        .finished(
            status: .done, agent: "codex", project: "backend", sessionId: "codex-passive-1", detail: "Build succeeded.",
            updatedAt: now),
        "codex passive done"
    )

    // Question on assistant message ending in ?
    try!
        (meta + "\n" + """
            {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Want me to push the tag?"}]}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now),
        .finished(
            status: .question, agent: "codex", project: "backend", sessionId: "codex-passive-1",
            detail: "Want me to push the tag?", updatedAt: now),
        "codex passive question"
    )

    // Cleared on turn_aborted
    try!
        (meta + "\n" + """
            {"type":"event_msg","payload":{"type":"turn_aborted"}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now),
        .cleared(sessionId: "codex-passive-1"),
        "codex passive cleared on abort"
    )

    // Codex error event -> failed, turn_context cwd, function_call -> working, agent_reasoning -> working
    let turnCtx = """
        {"type":"turn_context","payload":{"cwd":"/Users/me/projects/codex-ctx"}}
        """
    try!
        (turnCtx + "\n" + """
            {"type":"event_msg","payload":{"type":"error","message":"Sandbox failure"}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    let codexErr = SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now)
    assertEqual(
        codexErr?.sessionId, tmp.deletingPathExtension().lastPathComponent, "codex fallback sessionId from filename")
    assertEqual(
        codexErr,
        .finished(
            status: .failed, agent: "codex", project: "codex-ctx",
            sessionId: tmp.deletingPathExtension().lastPathComponent, detail: "Sandbox failure", updatedAt: now),
        "codex passive error event"
    )

    try!
        (meta + "\n" + """
            {"type":"event_msg","payload":{"type":"agent_reasoning","text":"Thinking..."}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now),
        .working(agent: "codex", project: "backend", sessionId: "codex-passive-1", updatedAt: now),
        "codex passive agent_reasoning working"
    )

    try!
        (meta + "\n" + """
            {"type":"response_item","payload":{"type":"function_call","name":"shell"}}
            """).write(to: tmp, atomically: true, encoding: .utf8)
    assertEqual(
        SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now),
        .working(agent: "codex", project: "backend", sessionId: "codex-passive-1", updatedAt: now),
        "codex passive function_call working"
    )

    // Empty file -> nil
    try! "".write(to: tmp, atomically: true, encoding: .utf8)
    assertNil(SessionFileParser.parseCodexSession(fileURL: tmp, modifiedAt: now), "codex empty file returns nil")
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

// 20. CodexHookProcessor edge cases (invalid JSON, transcript fallback, permission fallbacks, max_turns)
do {
    assertNil(CodexHookProcessor.process(payloadData: Data("not json".utf8), env: sampleEnv), "codex invalid JSON")
    assertNil(
        CodexHookProcessor.process(payloadData: encodeJSON(["hook_event_name": "UnknownEvent"]), env: sampleEnv),
        "codex unknown event")
    assertNil(
        CodexHookProcessor.process(
            payloadData: encodeJSON(["hook_event_name": "Stop", "stop_reason": "aborted"]), env: sampleEnv),
        "codex aborted without sessionId")

    let maxTurns = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "Stop",
            "session_id": "cx-mt",
            "stop_reason": "max_turns",
        ]), env: sampleEnv)
    assertEqual(maxTurns?.status, .failed, "codex max_turns failed")
    assertEqual(maxTurns?.detail, "max turns", "codex max_turns detail")
    assertEqual(maxTurns?.project, "codex", "codex default project name")

    let permPath = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "PermissionRequest",
            "session_id": "cx-p1",
            "tool_name": "Edit",
            "tool_input": ["file_path": "/tmp/foo/bar.swift"],
        ]), env: sampleEnv)
    assertEqual(permPath?.detail, "Edit: bar.swift", "codex permission file_path detail")

    let permToolOnly = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "PermissionRequest",
            "session_id": "cx-p2",
            "tool_name": "WebFetch",
        ]), env: sampleEnv)
    assertEqual(permToolOnly?.detail, "Approve WebFetch", "codex permission toolName detail")

    let permDefault = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "PermissionRequest",
            "session_id": "cx-p3",
        ]), env: sampleEnv)
    assertEqual(permDefault?.detail, "Permission requested", "codex permission default detail")

    // Transcript fallback (array content blocks + nested message)
    let tmp = URL(fileURLWithPath: "/tmp/codex-transcript-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let transcript = """
        {"role":"user","content":"Check tests"}
        {"message":{"role":"assistant","content":[{"text":"All green. Want me to commit?"}]}}
        """
    try! transcript.write(to: tmp, atomically: true, encoding: .utf8)
    let fromTranscript = CodexHookProcessor.process(
        payloadData: encodeJSON([
            "hook_event_name": "Stop",
            "session_id": "cx-t1",
            "transcript_path": tmp.path,
        ]), env: sampleEnv)
    assertEqual(fromTranscript?.status, .question, "codex transcript fallback detects question")
    assertEqual(fromTranscript?.detail, "All green. Want me to commit?", "codex transcript fallback detail")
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
        assertEqual(req?.focus?.cwd, "/Users/me/projects/my-app/sub", "claude \(event) focus cwd")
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

    // Events from inside a subagent carry agent_id but belong to the parent session
    let sub = claude(["hook_event_name": "PermissionRequest", "agent_id": "def456", "tool_name": "Bash"])
    assertEqual(sub?.conversationId, sid, "claude subagent event keeps the parent session")
    assertEqual(sub?.status, .approval, "claude subagent permission still needs the user")
}

print("Tests complete: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
