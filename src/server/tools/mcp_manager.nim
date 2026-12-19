## Starts the MCP servers listed in `mcp_servers.json` and registers their
## tools as `tkMcp` manifests whose entrypoint is "serverName::toolName".

import std/[json, os, strutils, tables, asyncdispatch]
import ../../common/types
import ./registry
import ./mcp_client

const TOOL_PREFIX* = "mcp_"
const ENTRY_SEP* = "::"

type
  McpServerConfig* = object
    name*: string
    command*: string
    args*: seq[string]
    env*: Table[string, string]
    enabled*: bool
    timeoutMs*: int

  McpServerEntry* = object
    config*: McpServerConfig
    client*: McpClient
    tools*: seq[McpToolDef]

  McpManager* = ref object
    servers*: Table[string, McpServerEntry]
    configs*: seq[McpServerConfig]
    failures*: Table[string, string]  ## server name -> why it did not start

var activeMcp*: McpManager  ## set at boot so the `mcp_servers` built-in can report status

proc newMcpManager*(): McpManager =
  McpManager(servers: initTable[string, McpServerEntry](),
             failures: initTable[string, string]())

# ── config parsing ────────────────────────────────────────────────────

proc loadMcpConfig*(path: string): seq[McpServerConfig] =
  ## Parse an MCP server config file. Returns an empty list when the file
  ## does not exist (no error).
  result = @[]
  if not fileExists(path):
    return
  var root: JsonNode
  try:
    root = parseJson(readFile(path))
  except CatchableError as e:
    stderr.writeLine("cerisier: failed to parse mcp config " & path & ": " & e.msg)
    return
  if root.kind != JArray:
    stderr.writeLine("cerisier: mcp config " & path & " must be a JSON array")
    return
  for node in root:
    if node.kind != JObject: continue
    let name = node{"name"}.getStr("")
    if name.len == 0: continue
    var args: seq[string] = @[]
    let argsNode = node{"args"}
    if argsNode != nil and argsNode.kind == JArray:
      for a in argsNode:
        args.add(a.getStr(""))
    var env: Table[string, string] = initTable[string, string]()
    let envNode = node{"env"}
    if envNode != nil and envNode.kind == JObject:
      for k, v in envNode:
        env[k] = v.getStr("")
    result.add(McpServerConfig(
      name: name,
      command: node{"command"}.getStr(""),
      args: args,
      env: env,
      enabled: node{"enabled"}.getBool(true),
      timeoutMs: node{"timeout_ms"}.getInt(120_000),
    ))

# ── lifecycle ─────────────────────────────────────────────────────────

proc startServer*(m: McpManager, cfg: McpServerConfig): Future[bool] {.async.} =
  ## Spawn, initialize, and discover tools for one server.
  ## Returns true on success; logs the failure reason otherwise.
  let cmd = cfg.command
  if cmd.len == 0:
    m.failures[cfg.name] = "no command configured"
    stderr.writeLine("cerisier: MCP server '" & cfg.name & "' has no command")
    return false

  let client = startMcpClient(cmd, cfg.args, cfg.env)
  client.timeoutMs = cfg.timeoutMs

  let initResp = await client.mcpInitialize("cerisier")
  if initResp.hasKey("error"):
    let msg = initResp["error"]["message"].getStr("initialize failed")
    m.failures[cfg.name] = "initialize failed: " & msg
    stderr.writeLine("cerisier: MCP '" & cfg.name & "' initialize failed: " & msg)
    client.mcpShutdown()
    return false

  var tools: seq[McpToolDef] = @[]
  try:
    tools = await client.mcpListTools()
  except CatchableError as e:
    m.failures[cfg.name] = "tools/list failed: " & e.msg
    stderr.writeLine("cerisier: MCP '" & cfg.name & "' tools/list failed: " & e.msg)
    client.mcpShutdown()
    return false

  m.servers[cfg.name] = McpServerEntry(config: cfg, client: client, tools: tools)
  stderr.writeLine("cerisier: MCP '" & cfg.name & "' ready (" & $tools.len & " tools)")
  true

proc startAll*(m: McpManager, configs: seq[McpServerConfig]): Future[void] {.async.} =
  ## Start every enabled server. Failures are logged, not fatal.
  m.configs = configs
  for cfg in configs:
    if not cfg.enabled:
      continue
    if cfg.name in m.servers:
      continue
    try:
      discard await m.startServer(cfg)
    except CatchableError as e:
      m.failures[cfg.name] = "failed to start: " & e.msg
      stderr.writeLine("cerisier: MCP '" & cfg.name & "' failed to start: " & e.msg)

proc stopAll*(m: McpManager) =
  for _, entry in m.servers:
    try:
      entry.client.mcpShutdown()
    except CatchableError:
      discard
  m.servers.clear()

# ── registry integration ──────────────────────────────────────────────

proc mcpToolName*(serverName, toolName: string): string =
  ## Canonical Cerisier tool name for an MCP tool.
  TOOL_PREFIX & serverName & "_" & toolName

proc statusJson*(m: McpManager): JsonNode =
  ## Per-server status for the `mcp_servers` built-in.
  result = newJArray()
  if m.isNil:
    return
  for cfg in m.configs:
    var node = %*{"server": cfg.name, "command": cfg.command & " " & cfg.args.join(" ")}
    if not cfg.enabled:
      node["status"] = %"disabled"
    elif cfg.name in m.servers:
      node["status"] = %"ready"
      var tools = newJArray()
      for td in m.servers[cfg.name].tools:
        tools.add(%*{"tool": mcpToolName(cfg.name, td.name), "description": td.description})
      node["tools"] = tools
    elif cfg.name in m.failures:
      node["status"] = %"failed"
      node["error"] = %m.failures[cfg.name]
    else:
      node["status"] = %"starting"
    result.add(node)

proc registerIntoRegistry*(m: McpManager, reg: ToolRegistry) =
  ## In-memory only: no .tool.json is written for MCP tools.
  for name, entry in m.servers:
    for td in entry.tools:
      let full = mcpToolName(name, td.name)
      let manifest = ToolManifest(
        name: full,
        description: td.description,
        kind: tkMcp,
        entrypoint: name & ENTRY_SEP & td.name,
        inputSchema: td.inputSchema,
        outputSchema: "",
        timeoutMs: entry.config.timeoutMs,
        permission: ptAsk,
        pathArgs: @[],
        viewJson: "",
      )
      reg.tools.add(manifest)

# ── dispatch ──────────────────────────────────────────────────────────

proc callTool*(m: McpManager, entrypoint: string, args: JsonNode): Future[string] {.async.} =
  ## Returns a Cerisier `{"ok": ..., "data": ...}` result string.
  let parts = entrypoint.split(ENTRY_SEP, 1)
  if parts.len != 2 or parts[0] notin m.servers:
    return $(%*{"ok": false, "error": "MCP server for '" & entrypoint & "' is not running"})
  return await m.servers[parts[0]].client.mcpCallToolText(parts[1], args)
