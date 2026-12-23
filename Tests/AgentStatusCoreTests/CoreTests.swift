import Foundation
import Testing

@testable import AgentStatusCore

@Suite("AgentStatusCore Tests")
struct CoreTests {
    private let sampleEnv: [String: String] = [
        "TERM_PROGRAM": "iTerm.app",
        "__CFBundleIdentifier": "com.googlecode.iterm2",
        "ITERM_SESSION_ID": "w0t2p0:024413B9-A194-4507-A9DF-5B882B24159D",
    ]

    private func encodeJSON(_ dict: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: dict)
    }

    @Test("Stop with NO_TOOL_CALL produces done")
    func stopDone() throws {
        let data = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "conversationId": "conv-1",
            "workspacePaths": ["/Users/me/projects/my-app"],
        ])
        let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
        #expect(req?.action == .set)
        #expect(req?.status == .done)
        #expect(req?.agent == "agy")
        #expect(req?.project == "my-app")
        #expect(req?.conversationId == "conv-1")
        #expect(req?.focus?.bundleId == "com.googlecode.iterm2")
        #expect(req?.focus?.itermSessionId == "w0t2p0:024413B9-A194-4507-A9DF-5B882B24159D")
    }

    @Test("Stop with ERROR produces failed")
    func stopError() throws {
        let data = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "ERROR",
            "error": "Model API timeout",
            "conversationId": "conv-2",
            "cwd": "/Users/me/projects/api",
        ])
        let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
        #expect(req?.action == .set)
        #expect(req?.status == .failed)
        #expect(req?.detail == "Model API timeout")
        #expect(req?.project == "api")
    }

    @Test("Stop with MAX_INVOCATIONS produces failed")
    func stopMaxInvocations() throws {
        let data = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "MAX_INVOCATIONS",
            "conversationId": "conv-3",
        ])
        let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
        #expect(req?.action == .set)
        #expect(req?.status == .failed)
    }

    @Test("Stop with USER_CANCELED clears conversation")
    func stopUserCanceled() throws {
        let data = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "USER_CANCELED",
            "conversationId": "conv-4",
        ])
        let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
        #expect(req?.action == .clear)
        #expect(req?.conversationId == "conv-4")
    }

    @Test("Stop detects plain-text question from transcript")
    func stopQuestionFromTranscript() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lines = """
            {"step_index":0,"type":"USER_INPUT","content":"Build it"}
            {"step_index":1,"type":"PLANNER_RESPONSE","content":"Done checking the repo. Should I use Swift or Python?"}
            """
        try lines.write(to: tmp, atomically: true, encoding: .utf8)

        let data = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "conversationId": "conv-5",
            "transcriptPath": tmp.path,
            "workspacePaths": ["/Users/me/projects/widget"],
        ])
        let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
        #expect(req?.action == .set)
        #expect(req?.status == .question)
    }

    @Test("Stop with statement transcript stays done")
    func stopStatementTranscript() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lines = """
            {"step_index":1,"type":"PLANNER_RESPONSE","content":"All 12 unit tests passed."}
            """
        try lines.write(to: tmp, atomically: true, encoding: .utf8)

        let data = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "conversationId": "conv-6",
            "transcriptPath": tmp.path,
        ])
        let req = AgyHookProcessor.process(payloadData: data, env: sampleEnv)
        #expect(req?.action == .set)
        #expect(req?.status == .done)
    }

    @Test("PreToolUse/PostToolUse on ask_question sets and clears question")
    func askQuestionLifecycle() throws {
        let preData = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-7",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": [
                "name": "ask_question",
                "args": [
                    "questions": [["question": "Which database do you want?"]]
                ],
            ],
        ])
        let preReq = AgyHookProcessor.process(payloadData: preData, env: sampleEnv)
        #expect(preReq?.action == .set)
        #expect(preReq?.status == .question)
        #expect(preReq?.detail == "Which database do you want?")

        let postData = try encodeJSON([
            "hookEventName": "PostToolUse",
            "conversationId": "conv-7",
            "toolCall": ["name": "ask_question", "args": [:]],
        ])
        let postReq = AgyHookProcessor.process(payloadData: postData, env: sampleEnv)
        #expect(postReq?.action == .clear)
        #expect(postReq?.status == .question)
        #expect(postReq?.conversationId == "conv-7")
    }

    @Test("BypassSandbox run_command sets approval, normal run_command does not")
    func bypassSandboxApproval() throws {
        let normalData = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-8",
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "swift test", "BypassSandbox": false],
            ],
        ])
        #expect(AgyHookProcessor.process(payloadData: normalData, env: sampleEnv) == nil)

        let bypassData = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-8",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "brew install jq", "BypassSandbox": true, "toolSummary": "Install jq"],
            ],
        ])
        let req = AgyHookProcessor.process(payloadData: bypassData, env: sampleEnv)
        #expect(req?.action == .set)
        #expect(req?.status == .approval)
        #expect(req?.detail == "Install jq")
        #expect(req?.delaySeconds == 30.0)

        let postBypass = try encodeJSON([
            "hookEventName": "PostToolUse",
            "conversationId": "conv-8",
            "toolCall": [
                "name": "run_command",
                "args": ["BypassSandbox": true],
            ],
        ])
        let postReq = AgyHookProcessor.process(payloadData: postBypass, env: sampleEnv)
        #expect(postReq?.action == .clear)
        #expect(postReq?.status == .approval)
    }

    @Test("write_file outside workspace or requesting feedback sets approval")
    func writeFileApproval() throws {
        let insideData = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-9",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": [
                "name": "write_file",
                "args": ["Path": "/Users/me/app/src/main.swift"],
            ],
        ])
        #expect(AgyHookProcessor.process(payloadData: insideData, env: sampleEnv) == nil)

        let outsideData = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-9",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": [
                "name": "write_file",
                "args": ["Path": "/Users/me/.gemini/config/hooks.json"],
            ],
        ])
        let outReq = AgyHookProcessor.process(payloadData: outsideData, env: sampleEnv)
        #expect(outReq?.action == .set)
        #expect(outReq?.status == .approval)
        #expect(outReq?.delaySeconds == 2.0)

        let feedbackData = try encodeJSON([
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
        #expect(fbReq?.action == .set)
        #expect(fbReq?.status == .approval)
        #expect(fbReq?.delaySeconds == nil)
    }

    @Test("read_file and edit_file on protected or outside-workspace paths set debounced approval")
    func readFileAndProtectedPathApproval() throws {
        let normalRead = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-9b",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/README.md"]],
        ])
        #expect(AgyHookProcessor.process(payloadData: normalRead, env: sampleEnv) == nil)

        let gitRead = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-9b",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/.git/config"]],
        ])
        let gitReq = AgyHookProcessor.process(payloadData: gitRead, env: sampleEnv)
        #expect(gitReq?.action == .set)
        #expect(gitReq?.status == .approval)
        #expect(gitReq?.detail == "File access: .git/config")
        #expect(gitReq?.delaySeconds == 2.0)

        let gitPost = try encodeJSON([
            "hookEventName": "PostToolUse",
            "conversationId": "conv-9b",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/app/.git/config"]],
        ])
        let gitPostReq = AgyHookProcessor.process(payloadData: gitPost, env: sampleEnv)
        #expect(gitPostReq?.action == .clear)
        #expect(gitPostReq?.status == .approval)

        let outsideRead = try encodeJSON([
            "hookEventName": "PreToolUse",
            "conversationId": "conv-9b",
            "workspacePaths": ["/Users/me/app"],
            "toolCall": ["name": "read_file", "args": ["Path": "/Users/me/.gitconfig"]],
        ])
        let outReq = AgyHookProcessor.process(payloadData: outsideRead, env: sampleEnv)
        #expect(outReq?.status == .approval)
        #expect(outReq?.detail == "Read outside workspace: .gitconfig")
        #expect(outReq?.delaySeconds == 2.0)
    }

    @Test("PreInvocation starts and refreshes working state")
    func preInvocationWorking() throws {
        let turnStart = try encodeJSON([
            "hookEventName": "PreInvocation",
            "invocationNum": 0,
            "conversationId": "conv-10",
            "workspacePaths": ["/Users/me/app"],
        ])
        let req0 = AgyHookProcessor.process(payloadData: turnStart, env: sampleEnv)
        #expect(req0?.action == .workingStart)
        #expect(req0?.agent == "agy")
        #expect(req0?.project == "app")
        #expect(req0?.conversationId == "conv-10")

        let midTurn = try encodeJSON([
            "hookEventName": "PreInvocation",
            "invocationNum": 3,
            "conversationId": "conv-10",
            "workspacePaths": ["/Users/me/app"],
        ])
        let req3 = AgyHookProcessor.process(payloadData: midTurn, env: sampleEnv)
        #expect(req3?.action == .workingStart)
        #expect(req3?.conversationId == "conv-10")
    }

    @Test("Stop with fullyIdle false is ignored for normal completion")
    func stopFullyIdleFalse() throws {
        let notIdle = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": false,
            "conversationId": "conv-10b",
            "rootConversationId": "conv-10b",
        ])
        #expect(AgyHookProcessor.process(payloadData: notIdle, env: sampleEnv) == nil)

        let idleNow = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": true,
            "conversationId": "conv-10b",
            "rootConversationId": "conv-10b",
        ])
        #expect(AgyHookProcessor.process(payloadData: idleNow, env: sampleEnv)?.status == .done)

        let errorWhileNotIdle = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "ERROR",
            "error": "Background crash",
            "fullyIdle": false,
            "conversationId": "conv-10b",
            "rootConversationId": "conv-10b",
        ])
        #expect(AgyHookProcessor.process(payloadData: errorWhileNotIdle, env: sampleEnv)?.status == .failed)
    }

    @Test("Subagent events with conversationId != rootConversationId are ignored")
    func subagentEventsIgnored() throws {
        let subStop = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": true,
            "conversationId": "sub-1",
            "rootConversationId": "root-1",
        ])
        #expect(AgyHookProcessor.process(payloadData: subStop, env: sampleEnv) == nil)

        let subPreInv = try encodeJSON([
            "hookEventName": "PreInvocation",
            "invocationNum": 0,
            "conversationId": "sub-1",
            "rootConversationId": "root-1",
        ])
        #expect(AgyHookProcessor.process(payloadData: subPreInv, env: sampleEnv) == nil)

        let rootStop = try encodeJSON([
            "hookEventName": "Stop",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": true,
            "conversationId": "root-1",
            "rootConversationId": "root-1",
        ])
        #expect(AgyHookProcessor.process(payloadData: rootStop, env: sampleEnv)?.status == .done)
    }

    @Test("FocusTarget falls back to TERM_PROGRAM mapping")
    func focusTargetFallback() {
        let target = FocusTarget.fromEnvironment(["TERM_PROGRAM": "ghostty", "TMUX_PANE": "%4"])
        #expect(target.bundleId == "com.mitchellh.ghostty")
        #expect(target.tmuxPane == "%4")
    }
}
