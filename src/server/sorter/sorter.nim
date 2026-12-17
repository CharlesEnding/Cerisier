## Image sorter: scans a local folder, classifies images through the SigLIP2
## service (services/siglip/server.py) and moves them into per-label folders.
## Moves never overwrite and never delete a source before the copy is verified.

import std/[asyncdispatch, httpclient, json, os, strutils, base64, algorithm]
import ../log

type
  ItemStatus* = enum isPending = "pending", isDone = "done", isError = "error", isMoved = "moved"

  SortItem* = object
    path*: string
    name*: string
    status*: ItemStatus
    label*: string      ## best label, set when status is isDone/isMoved
    score*: float
    error*: string

  SortJob* = ref object
    id*: int
    folder*: string
    items*: seq[SortItem]
    labels*: seq[string]
    running*: bool
    cancelled*: bool
    fatal*: string      ## set when the whole run had to stop (service unreachable)

const
  imageExts = [".jpg", ".jpeg", ".png", ".webp", ".bmp", ".gif", ".tif", ".tiff"]
  maxImageBytes = 64 * 1024 * 1024
  maxConsecutiveFailures = 3

proc scanImages*(folder: string): seq[SortItem] =
  ## Top-level images only, so already-sorted subfolders are left alone.
  for kind, path in walkDir(folder):
    if kind notin {pcFile, pcLinkToFile}: continue
    let name = extractFilename(path)
    if name.startsWith('.'): continue
    if splitFile(name).ext.toLowerAscii notin imageExts: continue
    result.add SortItem(path: path, name: name)
  result.sort(proc(a, b: SortItem): int = cmp(a.name, b.name))

proc parseLabels*(text: string): seq[string] =
  var seen: seq[string]
  for part in text.replace('\n', ',').split(','):
    let l = part.strip()
    if l.len > 0 and l.toLowerAscii notin seen:
      seen.add l.toLowerAscii
      result.add l

proc folderNameFor*(label: string): string =
  for c in label:
    result.add(if c in {'/', '\\', ':', '*', '?', '"', '<', '>', '|'} or c < ' ': '_' else: c)
  result = result.strip(chars = {' ', '.'})
  if result.len == 0: result = "_"

proc categoryDir*(folder, label: string): string =
  ## Reuses an existing subfolder whose name matches case-insensitively.
  let wanted = folderNameFor(label)
  for kind, path in walkDir(folder):
    if kind in {pcDir, pcLinkToDir} and extractFilename(path).toLowerAscii == wanted.toLowerAscii:
      return path
  folder / wanted

proc uniqueDest(dir, name: string): string =
  result = dir / name
  var n = 1
  let (_, base, ext) = splitFile(name)
  while fileExists(result) or dirExists(result) or symlinkExists(result):
    result = dir / (base & "_" & $n & ext)
    inc n

proc safeMove*(src, destDir: string): string =
  ## Returns the final path. On any failure the source is left untouched.
  createDir(destDir)
  let dest = uniqueDest(destDir, extractFilename(src))
  try:
    moveFile(src, dest)   # rename; falls back to copy + delete across filesystems
  except CatchableError:
    if not fileExists(src): raise
    discard tryRemoveFile(dest & ".part")
    copyFile(src, dest & ".part")
    if getFileSize(dest & ".part") != getFileSize(src):
      discard tryRemoveFile(dest & ".part")
      raise newException(IOError, "copy verification failed")
    moveFile(dest & ".part", dest)
    removeFile(src)
  if not fileExists(dest):
    raise newException(IOError, "destination missing after move: " & dest)
  dest

proc isTransport(code: HttpCode): bool = code.int >= 500

proc classifyOne(url: string, labels: seq[string], path: string): Future[tuple[scores: seq[float], err: string, transport: bool]] {.async.} =
  ## `transport` marks failures that say nothing about the image itself.
  var data: string
  try:
    if getFileSize(path) > maxImageBytes:
      return (@[], "file too large", false)
    data = readFile(path)
  except CatchableError as e:
    return (@[], "cannot read file: " & e.msg, false)
  let client = newAsyncHttpClient()
  defer: client.close()
  client.headers = newHttpHeaders({"Content-Type": "application/json"})
  try:
    let body = $(%*{"labels": labels, "image": encode(data)})
    let resp = await client.request(url & "/classify", httpMethod = HttpPost, body = body)
    let text = await resp.body
    let node = try: parseJson(text) except CatchableError: newJNull()
    if resp.code.is2xx:
      var scores: seq[float]
      for s in node{"scores"}: scores.add s.getFloat()
      if scores.len != labels.len:
        return (@[], "classifier returned a malformed reply", true)
      return (scores, "", false)
    let msg = node{"error"}.getStr(text)
    return (@[], $resp.code & ": " & msg, isTransport(resp.code))
  except CatchableError as e:
    return (@[], "classifier unreachable: " & e.msg, true)

proc runJob*(job: SortJob, sorterUrl: string) {.async.} =
  job.running = true
  job.cancelled = false
  job.fatal = ""
  var failures = 0
  try:
    for i in 0 ..< job.items.len:
      if job.cancelled: break
      if job.items[i].status in {isDone, isMoved}: continue
      var r = await classifyOne(sorterUrl, job.labels, job.items[i].path)
      if r.transport:
        await sleepAsync(500)
        r = await classifyOne(sorterUrl, job.labels, job.items[i].path)
      if r.err.len > 0:
        job.items[i].status = isError
        job.items[i].error = r.err
        logWarn("sorter", job.items[i].name & ": " & r.err)
        if r.transport:
          inc failures
          if failures >= maxConsecutiveFailures:
            job.fatal = "stopped after repeated classifier failures: " & r.err
            break
        continue
      failures = 0
      var best = 0
      for k in 1 ..< r.scores.len:
        if r.scores[k] > r.scores[best]: best = k
      job.items[i].status = isDone
      job.items[i].label = job.labels[best]
      job.items[i].score = r.scores[best]
      job.items[i].error = ""
  except CatchableError as e:
    job.fatal = e.msg
  job.running = false

proc applyMoves*(job: SortJob): tuple[moved, failed: int] =
  ## Per-item failures are recorded on the item and never stop the batch.
  for item in job.items.mitems:
    if item.status != isDone: continue
    try:
      item.path = safeMove(item.path, categoryDir(job.folder, item.label))
      item.status = isMoved
      inc result.moved
    except CatchableError as e:
      item.error = "move failed: " & e.msg
      inc result.failed
      logError("sorter", item.name & ": " & item.error)
