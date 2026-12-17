## The agent loop: ask the model, run the tools it calls, feed the results
## back, repeat until it answers without a tool call. Transport-agnostic: the
## web UI and the HTTP API both drive it through `AgentHooks`.

import std/[json, options, asyncdispatch, os, base64, strutils]
import ../db/database
import ../api/client
import ../api/session
import ../files/files
import ../tools/registry
import ../tools/executor
import ../tools/builtin
import ../tools/toolcalls
import ../log
import ../../common/types
import ./hooks
import ./prompt
import ./subagent

type
  LoopEnv* = ref object
    db*: Database
    api*: ApiClient
    registry*: ToolRegistry
    executor*: ToolExecutor
    dataDir*: string
    promptFile*: string

  TurnResult* = object
    reply*: StreamingReply
    history*: seq[ChatMsg]   ## the last history sent to the model

proc dropLeadingStamps(text: string): string =
  ## Old assistant messages start with copies of the `[yyyy-MM-dd HH:mm]` tags the
  ## harness used to add; the model would keep imitating them.
  const tagLen = 18
  var i = 0
  while i + tagLen <= text.len and text[i] == '[' and text[i + tagLen - 1] == ']' and
        text[i + 5] == '-' and text[i + 8] == '-' and text[i + 11] == ' ' and text[i + 14] == ':':
    i += tagLen
    while i < text.len and text[i] == ' ':
      inc i
  text[i .. ^1]
proc viewedImage(env: LoopEnv, toolResult: string, visionOk: bool): string =
  ## data: URI for a successful view_image result, or "" (not one / cannot be shown).
  if not visionOk or "image_" notin toolResult:
    return ""
  try:
    let data = parseJson(toolResult){"data"}
    let localPath = data{"image_path"}.getStr()
    if localPath.len > 0:
      if not fileExists(localPath):
        return ""
      return "data:" & data{"mime"}.getStr() & ";base64," & encode(readFile(localPath))
    let id = data{"image_file_id"}.getBiggestInt(0)
    if id == 0:
      return ""
    let f = env.db.getFile(id)
    if f.isNone:
      return ""
    let path = convDir(env.dataDir, f.get().conversationId) / f.get().storedName
    if not fileExists(path):
      return ""
    "data:" & f.get().mime & ";base64," & encode(readFile(path))
  except CatchableError:
    ""

proc buildHistory*(env: LoopEnv, convId: int64, visionOk: bool): seq[ChatMsg] =
  ## The main model's context: system prompt (tools, formatting, todo + file
  ## snapshot) plus the *top-level* messages. Messages that belong to a
  ## sub-agent (they have a parent) are deliberately left out — keeping them
  ## out of this context is the whole point of sub-agents.
  result = @[]
  let sys = buildSystemPrompt(env.db, env.registry, convId, env.promptFile)
  if sys.len > 0:
    result.add(chatMsg("system", sys))
  var rows: seq[(int64, string, string, string, string)] = @[]
  var lastUser = -1
  for row in env.db.messagesForConversation(convId):
    if row[1].len == 0:
      if row[2] == "user":
        lastUser = rows.len
      rows.add(row)
  var pendingReasoning = ""
  for i, (mid, parentId, role, msgContent, _) in rows:
    if role == "reasoning":
      # The backend keeps every reasoning it is sent, so only the current turn's goes back.
      if i > lastUser:
        pendingReasoning.add(msgContent)
      continue
    if role == "user":
      let text = msgContent
      let att = describeAttachments(env.db, env.dataDir, mid, visionOk)
      if att.note.len > 0 or att.images.len > 0:
        result.add(chatMsg(role, text & att.note, att.images))
      else:
        result.add(chatMsg(role, text))
      continue
    if role == "tool":
      result.add(chatMsg(role, msgContent))
      let img = viewedImage(env, msgContent, visionOk)
      if img.len > 0:
        result.add(chatMsg("user", "[Image requested by view_image]", @[img]))
      continue
    var msg = chatMsg(role, if role == "assistant": dropLeadingStamps(msgContent) else: msgContent)
    if role == "assistant":
      msg.reasoning = pendingReasoning
      pendingReasoning = ""
    result.add(msg)

proc runBuiltinCall(env: LoopEnv, convId, assistantMsgId: int64, hooks: AgentHooks,
                    toolName, argsJson: string): string =
  ## Runs a built-in tool (todo_write, write_file, read_file, list_files),
  ## records it like any other tool call and returns the result JSON.
  let benv = BuiltinEnv(db: env.db, dataDir: env.dataDir, convId: convId, messageId: assistantMsgId)
  let res = runBuiltin(benv, toolName, argsJson)
  let status = if res.ok: $tcsSucceeded else: $tcsFailed
  let tcId = env.db.createToolCall(assistantMsgId, toolName, argsJson)
  env.db.setToolCallResult(tcId, status, res.resultJson)
  for ev in res.events:
    hooks.emit(ev)
  hooks.emit(%*{"type": "tool_call_result", "id": tcId, "name": toolName, "args": argsJson,
                "status": status, "result": res.resultJson})
  if toolName == doneToolName:
    hooks.doneCalled = true
  result = res.resultJson

proc runSubAgentCall(env: LoopEnv, convId, assistantMsgId: int64, hooks: AgentHooks,
                     sess: ChatSession, argsJson: string): Future[string] {.async.} =
  ## Executes `spawn_subagent`: runs the sub-agent to completion (streaming its
  ## progress through `hooks`) and returns the result JSON for the parent.
  let tcId = env.db.createToolCall(assistantMsgId, subagentToolName, argsJson)
  var outJson = ""
  var status = $tcsFailed
  let verr = validateBuiltinArgs(subagentToolName, argsJson)
  if verr.len > 0:
    outJson = $(%*{"ok": false, "error": verr})
  else:
    let a = parseJson(argsJson)
    var allow: seq[string] = @[]
    let toolNames = a{"tools"}
    if toolNames != nil and toolNames.kind == JArray:
      for t in toolNames:
        allow.add(t.getStr())
    let senv = SubAgentEnv(db: env.db, api: env.api, registry: env.registry,
      executor: env.executor, dataDir: env.dataDir, promptFile: env.promptFile, convId: convId,
      parentMessageId: assistantMsgId, model: sess.entry, hooks: hooks)
    var res = SubAgentResult(ok: false, report: "", error: "", rounds: 0)
    try:
      res = await runSubAgent(senv, a["task"].getStr(), a{"context"}.getStr(""), allow,
                              a{"continue_id"}.getBiggestInt(0).int64)
    except CatchableError as e:
      res.error = e.msg
      logError("subagent", "crashed: " & $e.name & ": " & e.msg)
    if res.ok:
      status = $tcsSucceeded
      outJson = $(%*{"ok": true, "data": {"report": res.report, "rounds": res.rounds, "subagent_id": res.id}})
    else:
      let reason = if res.error.len > 0: res.error else: "the sub-agent failed"
      outJson = $(%*{"ok": false, "error": reason, "subagent_id": res.id})
  env.db.setToolCallResult(tcId, status, outJson)
  hooks.emit(%*{"type": "tool_call_result", "id": tcId, "name": subagentToolName,
                "args": argsJson, "status": status, "result": outJson})
  result = outJson

proc runAgentTurn*(env: LoopEnv, convId: int64, sess: ChatSession,
                   hooks: AgentHooks): Future[TurnResult] {.async.} =
  ## Runs the loop for the conversation's latest user message. Persists the
  ## assistant/reasoning/tool messages; streams `assistant_token`,
  ## `reasoning_token`, `tool_call_result`, ... through `hooks.emit`. The
  ## returned reply carries the visible final text (tool-call tags stripped).
  while true:
    let history = buildHistory(env, convId, sess.entry.images)
    result.history = history
    logInfo("api", "sendTurn model=" & sess.model & " messages=" & $history.len &
            " effort=" & (if sess.effort.len > 0: sess.effort else: sess.entry.reasoningEffort & " (model default)"))
    let onToken = proc(tok: string): Future[void] {.gcsafe.} =
      hooks.emit(%*{"type": "assistant_token", "content": tok})
      result = newFuture[void]("onToken")
      result.complete()
    let onReasoning = proc(tok: string): Future[void] {.gcsafe.} =
      hooks.emit(%*{"type": "reasoning_token", "content": tok})
      result = newFuture[void]("onReasoning")
      result.complete()
    let reply = await sess.sendTurnStreaming(history, onToken, onReasoning, hooks.isCancelled)
    hooks.emit(%*{"type": "usage", "used": sess.promptTokens + sess.completionTokens, "ctx": sess.ctxSize})

    if reply.reasoning.len > 0:
      discard env.db.addMessage(convId, none(int64), "reasoning", reply.reasoning)

    let calls = parseToolCalls(reply.content, env.registry)
    if calls.len == 0 or hooks.isCancelled():
      let visible = stripToolCalls(reply.content)
      if visible.len > 0:
        discard env.db.addMessage(convId, none(int64), "assistant", visible)
      result.reply = StreamingReply(content: visible, reasoning: reply.reasoning, error: reply.error)
      return

    let assistantMsgId = env.db.addMessage(convId, none(int64), "assistant", reply.content)
    for call in calls:
      var resultJson = ""
      if call.malformed:
        resultJson = $(%*{"ok": false, "error": call.error})
      elif hooks.isCancelled():
        resultJson = $(%*{"ok": false, "error": "cancelled"})
      elif call.name == subagentToolName:
        resultJson = await runSubAgentCall(env, convId, assistantMsgId, hooks, sess, call.argsJson)
      elif isBuiltin(call.name):
        resultJson = runBuiltinCall(env, convId, assistantMsgId, hooks, call.name, call.argsJson)
      else:
        let d = await env.executor.dispatchToolCall(convId, assistantMsgId, call.name,
                                                     call.argsJson, hooks.askApproval)
        resultJson = if d.resultJson.len > 0: d.resultJson else: $(%*{"ok": false, "error": d.status})
        hooks.emit(%*{"type": "tool_call_result", "id": d.id, "name": call.name,
                      "args": call.argsJson, "status": d.status, "result": d.resultJson})
      discard env.db.addMessage(convId, none(int64), "tool", resultJson)
    if hooks.doneCalled:
      let visible = stripToolCalls(reply.content)
      if visible.len > 0:
        discard env.db.addMessage(convId, none(int64), "assistant", visible)
      result.reply = StreamingReply(content: visible, reasoning: reply.reasoning, error: reply.error)
      return
    if hooks.isCancelled():
      result.reply = StreamingReply(content: "", reasoning: "", error: "")
      return
