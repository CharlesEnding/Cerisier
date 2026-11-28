## How an agent loop talks to whatever drives it (the web UI, the HTTP API).
## Everything goes through `emit` so events stay in order with streamed tokens.

import std/json
import ../tools/executor

type
  AgentHooks* = ref object
    emit*: proc(ev: JsonNode) {.gcsafe.}
    askApproval*: ApprovalHook
    isCancelled*: proc(): bool {.gcsafe.}
    autoMode*: bool       ## when true, tools requiring approval are auto-denied
    doneCalled*: bool     ## set to true when the agent calls the `done` tool
