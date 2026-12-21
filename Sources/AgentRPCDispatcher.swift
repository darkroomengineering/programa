import Foundation

/// Owns helper JSON-RPC routing so TerminalController's protocol adapter stays focused on
/// request framing, policy, and response encoding.
enum AgentRPCDispatcher {
    static func dispatch(
        method: String,
        params: [String: Any],
        controller: TerminalController
    ) -> TerminalController.V2CallResult? {
        switch method {
        case "agent.task.start":
            return controller.v2AgentTaskStart(params: params)
        case "agent.task.claim":
            return controller.v2AgentTaskClaim(params: params)
        case "agent.task.update":
            return controller.v2AgentTaskUpdate(params: params)
        case "agent.task.finish":
            return controller.v2AgentTaskFinish(params: params)
        case "agent.task.finish_session":
            return controller.v2AgentTaskFinishSession(params: params)
        case "agent.task.list":
            return controller.v2AgentTaskList(params: params)
        case "agent.task.wait":
            return controller.v2AgentTaskWait(params: params)
        case "agent.spawn":
            return controller.v2AgentSpawn(params: params)
        case "agent.event":
            return controller.v2AgentEvent(params: params)
        case "agent.needs_input":
            return controller.v2AgentNeedsInput(params: params)
        case "agent.ask":
            return controller.v2AgentAsk(params: params)
        case "agent.ask.close":
            return controller.v2AgentAskClose(params: params)
        case "agent.detection.list":
            return controller.v2AgentDetectionList(params: params)
        case "agent.detection.classify":
            return controller.v2AgentDetectionClassify(params: params)
        case "agent.prompt":
            return controller.v2AgentPrompt(params: params)
        case "browsee.trust_key":
            return controller.v2BrowseeTrustKey(params: params)
        case "board.status":
            return controller.v2BoardStatus(params: params)
        case "board.task.create":
            return controller.v2BoardTaskCreate(params: params)
        case "board.task.list":
            return controller.v2BoardTaskList(params: params)
        case "board.task.claim":
            return controller.v2BoardTaskClaim(params: params)
        case "board.task.renew":
            return controller.v2BoardTaskRenew(params: params)
        case "board.task.post":
            return controller.v2BoardTaskPost(params: params)
        case "board.task.complete":
            return controller.v2BoardTaskComplete(params: params)
        case "board.task.fail":
            return controller.v2BoardTaskFail(params: params)
        default:
            return nil
        }
    }
}
