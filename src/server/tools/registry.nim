## Tool manifest loading: scans a directory for `*.tool.json` manifests
## describing Nim/Python/shell tools.

import std/[json, os, strformat, strutils]
import ../../common/types

proc parsePermission(node: JsonNode): ToolPermission =
  ## `permission: "auto"|"ask"|"deny"` takes precedence; falls back to the
  ## legacy `auto_run: true/false` key (pre-permission-model manifests) for
  ## backward compatibility, defaulting to `ask` otherwise.
  if node.hasKey("permission"):
    try:
      return parseEnum[ToolPermission](node["permission"].getStr("ask"))
    except ValueError:
      return ptAsk
  if node{"auto_run"}.getBool(false):
    return ptAuto
  ptAsk

proc parsePathArgs(node: JsonNode): seq[string] =
  ## Names of input fields that hold filesystem paths, read from the manifest's
  ## optional `path_args` array. Used by the `auto_workdir` permission gate.
  result = @[]
  let n = node{"path_args"}
  if n != nil and n.kind == JArray:
    for e in n:
      if e.kind == JString:
        result.add(e.getStr())

proc parseManifest(node: JsonNode): ToolManifest =
  var viewJson = ""
  if node.hasKey("view"):
    viewJson = $node["view"]
  ToolManifest(
    name: node{"name"}.getStr(""),
    description: node{"description"}.getStr(""),
    kind: parseEnum[ToolKind](node{"kind"}.getStr("shell")),
    entrypoint: node{"entrypoint"}.getStr(""),
    inputSchema: $node{"input_schema"},
    outputSchema: $node{"output_schema"},
    timeoutMs: node{"timeout_ms"}.getInt(30_000),
    permission: parsePermission(node),
    pathArgs: parsePathArgs(node),
    viewJson: viewJson,
  )

proc scanToolsDir*(dir: string): seq[ToolManifest] =
  result = @[]
  if not dirExists(dir):
    return
  ## Relative `entrypoint` paths (e.g. "tools/scripts/foo.py") are resolved
  ## against the tools dir's parent so tool scripts run correctly regardless
  ## of the server process's current working directory at launch.
  let root = dir.parentDir()
  for path in walkFiles(dir / "*.tool.json"):
    try:
      let node = parseJson(readFile(path))
      var m = parseManifest(node)
      if m.kind in {tkPython, tkNimBinary} and not m.entrypoint.isAbsolute():
        m.entrypoint = root / m.entrypoint
      result.add(m)
    except CatchableError as e:
      stderr.writeLine("cerisier: failed to load tool manifest " & path & ": " & e.msg)

type
  ToolRegistry* = ref object
    dir: string
    tools*: seq[ToolManifest]

proc newToolRegistry*(dir: string): ToolRegistry =
  ToolRegistry(dir: dir, tools: scanToolsDir(dir))

proc reload*(reg: ToolRegistry) =
  ## MCP tools have no manifest file, so carry them over.
  var tools = scanToolsDir(reg.dir)
  for t in reg.tools:
    if t.kind == tkMcp:
      tools.add(t)
  reg.tools = tools

proc manifestPath(reg: ToolRegistry, name: string): string =
  reg.dir / (name & ".tool.json")

proc saveManifest*(reg: ToolRegistry, m: ToolManifest) =
  ## Writes/overwrites `<name>.tool.json` and reloads the registry.
  createDir(reg.dir)
  let node = %*{
    "name": m.name,
    "description": m.description,
    "kind": $m.kind,
    "entrypoint": m.entrypoint,
    "input_schema": (try: parseJson(m.inputSchema) except CatchableError: newJObject()),
    "output_schema": (try: parseJson(m.outputSchema) except CatchableError: newJObject()),
    "timeout_ms": m.timeoutMs,
    "permission": $m.permission,
    "path_args": m.pathArgs,
  }
  if m.viewJson.len > 0:
    node["view"] = (try: parseJson(m.viewJson) except CatchableError: newJObject())
  writeFile(reg.manifestPath(m.name), node.pretty())
  reg.reload()

proc deleteManifest*(reg: ToolRegistry, name: string) =
  let path = reg.manifestPath(name)
  if fileExists(path):
    removeFile(path)
  reg.reload()

proc find*(reg: ToolRegistry, name: string): ToolManifest =
  for t in reg.tools:
    if t.name == name:
      return t
  raise newException(KeyError, "unknown tool: " & name)

proc viewsJson*(reg: ToolRegistry): string =
  ## name -> the raw "view" JSON block, for the chat client (window.CERISIER_VIEWS).
  ## Tools with no view block are omitted; the client uses its default for those.
  let res = newJObject()
  for t in reg.tools:
    if t.viewJson.len == 0:
      continue
    let v = try: parseJson(t.viewJson) except CatchableError: newJObject()
    res[t.name] = v
  $(res)

proc viewRendererPath*(reg: ToolRegistry, name: string): string =
  ## Resolve the manifest "view.renderer" path (project-relative, like entrypoint)
  ## for a tool to an absolute on-disk path, or "" if the tool ships no renderer.
  var m: ToolManifest
  try:
    m = reg.find(name)
  except KeyError:
    return ""
  if m.viewJson.len == 0:
    return ""
  let view = try: parseJson(m.viewJson) except CatchableError: newJObject()
  if view.kind != JObject or not view.hasKey("renderer"):
    return ""
  let rel = view["renderer"].getStr("")
  if rel.len == 0 or rel.contains(".."):
    return ""
  let root = reg.dir.parentDir()
  result = root / rel

proc toolCallPreamble*(): seq[string] =
  ## The exact `<tool_call>` syntax the model must use (shared by the plain
  ## fragment below and the full prompt built in agent/prompt.nim).
  @[
    "You have access to the following tools. To call one, emit exactly:",
    "<tool_call>\n<function=tool_name>\n<parameter=param_name>\nvalue\n</parameter>\n</function>\n</tool_call>",
    "Write string values as plain text, with no quotes or escaping. Write objects, arrays, numbers and booleans as JSON.",
    "You may emit several in one reply: they run in order and you get all their results before your next reply. Batch independent calls (reads, searches, listings) this way instead of making one call per reply.",
  ]

proc toolDescriptionLines*(reg: ToolRegistry, allow: seq[string] = @[]): seq[string] =
  ## One description + schema line pair per registered tool. A non-empty
  ## `allow` restricts the list (used for sub-agents).
  result = @[]
  for t in reg.tools:
    if allow.len > 0 and t.name notin allow:
      continue
    let approvalNote = if t.permission == ptAsk: " (requires user approval before it runs)"
                        elif t.permission == ptDeny: " (currently disabled)"
                        else: ""
    result.add(&"- {t.name}: {t.description}{approvalNote}")
    result.add(&"  input schema: {t.inputSchema}")

proc systemPromptFragment*(reg: ToolRegistry): string =
  ## Tells the model what tools exist and the exact `<tool_call>` syntax to
  ## use to invoke one. Empty tool list -> empty string (no prompt bloat).
  if reg.tools.len == 0:
    return ""
  var lines = toolCallPreamble()
  lines.add("")
  lines.add(toolDescriptionLines(reg))
  lines.join("\n")

