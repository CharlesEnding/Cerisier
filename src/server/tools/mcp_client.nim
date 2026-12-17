## MCP stdio client: JSON-RPC 2.0 over newline-delimited messages, one server
## process per client. stderr is merged into stdout; non-JSON-RPC lines are dropped.

import std/[osproc, os, posix, json, strutils, strtabs, tables, asyncdispatch]

const MCP_PROTOCOL_VERSION* = "2024-11-05"

type
  McpToolDef* = object
    name*: string
    description*: string
    inputSchema*: string   ## raw JSON-Schema string from the server

  McpClient* = ref object
    process: Process
    buffer: string         ## partial stdout accumulator across reads
    responses: Table[int, JsonNode] ## received, not yet claimed by their request
    nextId: int
    connected: bool
    timeoutMs*: int

# ── small async helper ────────────────────────────────────────────────

proc wakeAfterMs(ms: int): Future[void] =
  let fut = newFuture[void]("mcpWake")
  addTimer(ms, true, proc(fd: AsyncFD): bool {.gcsafe.} =
    fut.complete()
    true)
  fut

# ── lifecycle ─────────────────────────────────────────────────────────

proc startMcpClient*(command: string, args: seq[string],
                     env: Table[string, string] = initTable[string, string]()): McpClient =
  var envTable: StringTableRef = nil ## nil inherits our environment
  if env.len > 0:
    envTable = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): envTable[k] = v
    for k, v in env: envTable[k] = v
  let p = startProcess(command, args = args, env = envTable,
    options = {poUsePath, poStdErrToStdOut})
  let fd = p.outputHandle.cint
  discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
  McpClient(process: p, nextId: 1, timeoutMs: 120_000)

proc mcpShutdown*(c: McpClient) =
  ## Kill the server process and close its handles.
  if c.process.running():
    c.process.kill()
  c.process.close()
  c.connected = false

# ── raw I/O ───────────────────────────────────────────────────────────

proc sendLine*(c: McpClient, data: string) =
  ## Write a newline-terminated line to the server's stdin.
  let line = data & "\n"
  var written = 0
  while written < line.len:
    let n = posix.write(c.process.inputHandle, addr line[written], line.len - written)
    if n <= 0:
      raise newException(IOError, "MCP stdin write failed (server may have exited)")
    written += n

proc drainStdout*(c: McpClient) =
  ## Non-blocking read of whatever the server has written.
  var chunk = newString(65536)
  while true:
    let n = posix.read(c.process.outputHandle, addr chunk[0], chunk.len)
    if n <= 0:
      break
    c.buffer.add(chunk[0 ..< min(n, chunk.len)])

proc takeJsonRpcLines*(c: McpClient): seq[JsonNode] =
  ## Extract complete JSON-RPC message lines from the buffer.
  ## Lines without `"jsonrpc"` (stderr noise, malformed output) are dropped.
  result = @[]
  var pos = 0
  while true:
    let nl = c.buffer.find('\n', pos)
    if nl < 0: break
    let line = c.buffer[pos ..< nl]
    pos = nl + 1
    if line.len == 0: continue
    try:
      let node = parseJson(line)
      if node.kind == JObject and node.hasKey("jsonrpc"):
        result.add(node)
    except CatchableError:
      discard
  c.buffer = c.buffer[pos .. ^1]

# ── protocol methods ──────────────────────────────────────────────────

proc rpcError(id, code: int, msg: string): JsonNode =
  %*{"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": msg}}

proc mcpRequest*(c: McpClient, rpcMethod: string, params: JsonNode): Future[JsonNode] {.async.} =
  let id = c.nextId
  c.nextId += 1
  c.sendLine($(%*{"jsonrpc": "2.0", "id": id, "method": rpcMethod, "params": params}))

  var elapsed = 0
  while true:
    c.drainStdout()
    ## Park every response by id so concurrent requests don't drop each other's.
    for msg in c.takeJsonRpcLines():
      if msg.hasKey("id") and not msg.hasKey("method"):
        c.responses[msg["id"].getInt(-1)] = msg
    var response: JsonNode
    if c.responses.pop(id, response):
      return response
    if not c.process.running():
      return rpcError(id, -1, "MCP server exited before responding")
    if elapsed >= c.timeoutMs:
      return rpcError(id, -32001, "MCP request timed out after " & $c.timeoutMs & "ms")
    await wakeAfterMs(50)
    elapsed += 50

proc mcpInitialize*(c: McpClient, clientName: string): Future[JsonNode] {.async.} =
  ## Handshake: `initialize` → server responds → `notifications/initialized`.
  let clientInfo = newJObject()
  clientInfo["name"] = %(clientName)
  clientInfo["version"] = %("1.0")
  let params = newJObject()
  params["protocolVersion"] = %(MCP_PROTOCOL_VERSION)
  params["clientInfo"] = clientInfo
  params["capabilities"] = newJObject()
  let resp = await c.mcpRequest("initialize", params)
  if resp.hasKey("error"):
    return resp
  ## Send the initialized notification (no response expected).
  let notif = %*{"jsonrpc": "2.0", "method": "notifications/initialized"}
  c.sendLine($notif)
  c.connected = true
  resp

proc mcpListTools*(c: McpClient): Future[seq[McpToolDef]] {.async.} =
  ## Return every tool the server advertises.
  let resp = await c.mcpRequest("tools/list", %*{})
  if resp.hasKey("error"):
    raise newException(IOError, "tools/list failed: " & resp["error"]["message"].getStr("unknown"))
  result = @[]
  let tools = resp{"result"}{"tools"}
  if tools != nil and tools.kind == JArray:
    for t in tools:
      if t.kind != JObject: continue
      result.add(McpToolDef(
        name: t{"name"}.getStr(""),
        description: t{"description"}.getStr(""),
        inputSchema: if t.hasKey("inputSchema"): $t["inputSchema"] else: "{}",
      ))

proc mcpCallTool*(c: McpClient, name: string, arguments: JsonNode): Future[JsonNode] {.async.} =
  ## Invoke a tool on the server and return the raw JSON-RPC response.
  let params = %*{"name": name, "arguments": arguments}
  await c.mcpRequest("tools/call", params)

proc mcpCallToolText*(c: McpClient, name: string, arguments: JsonNode): Future[string] {.async.} =
  ## Invoke a tool and return a Cerisier-formatted `{"ok":…, "data":…}` JSON
  ## string, mapping MCP's `content` array to `data.text` + `data.images`.
  let resp = await c.mcpCallTool(name, arguments)

  if resp.hasKey("error"):
    let errMsg = resp["error"]["message"].getStr("MCP error")
    return $(%*{"ok": false, "error": errMsg})

  let result = resp{"result"}
  if result.isNil or result.kind != JObject:
    return $(%*{"ok": false, "error": "invalid MCP response"})

  let isError = result{"isError"}.getBool(false)
  var texts: seq[string] = @[]
  var images: JsonNode = newJArray()

  let content = result{"content"}
  if content != nil and content.kind == JArray:
    for item in content:
      if item.kind != JObject: continue
      let t = item{"type"}.getStr("")
      if t == "text":
        texts.add(item{"text"}.getStr(""))
      elif t == "image":
        images.add(item)
      elif t == "resource":
        ## Embedded resource: fold its text content (if any) into texts.
        let rc = item{"resource"}
        if rc != nil and rc.kind == JObject:
          let tc = rc{"text"}.getStr("")
          if tc.len > 0: texts.add(tc)

  let joined = texts.join("\n")
  if isError:
    return $(%*{"ok": false, "error": if joined.len > 0: joined else: "MCP tool reported error"})
  let data = newJObject()
  data["text"] = %(joined)
  data["images"] = images
  return $(%*{"ok": true, "data": data})
