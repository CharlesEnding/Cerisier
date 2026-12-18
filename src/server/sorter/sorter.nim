## Image sorter: scans a local folder, classifies images through the SigLIP2
## service (services/siglip/server.py) and moves them into per-label folders.
## Moves never overwrite and never delete a source before the copy is verified.
## The page shows thumbnails made by tools/scripts/sorter_thumbs.py.

import std/[asyncdispatch, httpclient, json, os, osproc, strutils, base64, algorithm, locks, tables, hashes, times]
import ../log

type
  ItemStatus* = enum isPending = "pending", isDone = "done", isError = "error", isMoved = "moved"

  ThumbState* = enum tsPending = "0", tsReady = "1", tsFailed = "2"

  Label* = object
    folder*: string     ## destination folder name, shown as the result
    caption*: string    ## text the classifier scores the image against

  SortItem* = object
    path*: string
    name*: string
    thumb*: string      ## thumbnail file stem: identifies path + mtime + size
    thumbState*: ThumbState
    status*: ItemStatus
    label*: string      ## best label, set when status is isDone/isMoved
    score*: float
    error*: string

  SortJob* = ref object
    id*: int
    folder*: string
    items*: seq[SortItem]
    labels*: seq[Label]
    running*: bool
    cancelled*: bool
    fatal*: string      ## set when the whole run had to stop (service unreachable)
    worker: Process     ## thumbnail worker, nil once reaped
    thumbCursor: int    ## first item whose thumbnail is still pending
    thumbError: string

const
  imageExts = [".jpg", ".jpeg", ".png", ".webp", ".bmp", ".gif", ".tif", ".tiff"]
  maxImageBytes = 64 * 1024 * 1024
  maxConsecutiveFailures = 3
  classifierConcurrency = 8   ## requests in flight; the service batches them
  thumbScanAhead = 64   ## pending thumbnails checked past the cursor per poll

proc thumbKey(path: string): string =
  var stamp = ""
  try:
    let info = getFileInfo(path)
    stamp = $info.lastWriteTime.toUnix & "." & $info.lastWriteTime.nanosecond & "." & $info.size
  except CatchableError: discard
  toHex(hash(path & "\0" & stamp))

proc scanImages*(folder: string): seq[SortItem] =
  ## Top-level images only, so already-sorted subfolders are left alone.
  for kind, path in walkDir(folder):
    if kind notin {pcFile, pcLinkToFile}: continue
    let name = extractFilename(path)
    if name.startsWith('.'): continue
    if splitFile(name).ext.toLowerAscii notin imageExts: continue
    result.add SortItem(path: path, name: name, thumb: thumbKey(path))
  result.sort(proc(a, b: SortItem): int = cmp(a.name, b.name))

proc parseLabels*(text: string): seq[Label] =
  ## "folder: description" per line; a bare word is both folder and a short caption.
  ## Descriptions may contain commas, so commas only separate bare words.
  ## A folder may repeat with other descriptions; the best-scoring one decides.
  let parts = if ':' in text: text.split('\n') else: text.replace('\n', ',').split(',')
  for part in parts:
    let p = part.strip()
    if p.len == 0: continue
    let colon = p.find(':')
    var folder = p
    var caption = "this is a photo of " & p.toLowerAscii & "."
    if colon >= 0:
      folder = p[0 ..< colon].strip()
      let desc = p[colon + 1 .. ^1].strip()
      if desc.len > 0: caption = desc
      elif folder.len > 0: caption = "this is a photo of " & folder.toLowerAscii & "."
    if folder.len == 0: continue
    var dup = false
    for l in result:
      if cmpIgnoreCase(l.folder, folder) != 0: continue
      folder = l.folder   # first spelling wins, so results show one name
      if cmpIgnoreCase(l.caption, caption) == 0: dup = true
    if not dup: result.add Label(folder: folder, caption: caption)

proc folderCount*(labels: seq[Label]): int =
  ## Exact comparison is enough: parseLabels gives a repeated folder one spelling.
  var seen: seq[string]
  for l in labels:
    if l.folder notin seen: seen.add l.folder
  seen.len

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

type ClassifyResult = tuple[scores: seq[float], err: string, transport: bool]

proc failed(err: string, transport = false): ClassifyResult =
  ## Built at run time: this nim-#devel segfaults when an async proc returns an all-constant tuple.
  (@[], err, transport)

proc classifyOne(url: string, labels: seq[string], path: string): Future[ClassifyResult] {.async.} =
  ## `transport` marks failures that say nothing about the image itself.
  var data: string
  try:
    if getFileSize(path) > maxImageBytes:
      return failed("file too large")
    data = readFile(path)
  except CatchableError as e:
    return failed("cannot read file: " & e.msg)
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
        return failed("classifier returned a malformed reply", transport = true)
      return (scores, "", false)
    let msg = node{"error"}.getStr(text)
    return failed($resp.code & ": " & msg, isTransport(resp.code))
  except CatchableError as e:
    return failed("classifier unreachable: " & e.msg, transport = true)

# The server handles requests on several threads and --mm:arc refcounts are
# not atomic, so jobs are only ever touched by id under this lock and a
# SortJob ref is never copied out of the table.
var
  jobsLock: Lock
  jobs: Table[int, SortJob]
  nextJobId = 0

initLock(jobsLock)

template locked(body: untyped) =
  {.cast(gcsafe).}:
    withLock jobsLock:
      body

proc newJob*(folder: string, items: seq[SortItem]): int =
  locked:
    inc nextJobId
    result = nextJobId
    jobs[result] = SortJob(id: result, folder: folder, items: items)

proc stopWorker(job: SortJob, why: string) =
  ## Caller holds the lock. Thumbnails still pending are given up on.
  if job.worker == nil: return
  if job.worker.peekExitCode == -1:
    job.worker.terminate()
    discard job.worker.waitForExit(2000)
  job.worker.close()
  job.worker = nil
  for it in job.items.mitems:
    if it.thumbState == tsPending: it.thumbState = tsFailed
  job.thumbCursor = job.items.len
  job.thumbError = why

proc startThumbs*(id: int, thumbDir, script: string) =
  ## One worker at a time: a new scan stops the previous job's worker.
  locked:
    for other in jobs.values:
      if other.id != id: stopWorker(other, "stopped: another folder was loaded")
    if id notin jobs: return
    let job = jobs[id]
    try:
      createDir(thumbDir)
      var manifest = newJArray()
      for it in job.items:
        discard tryRemoveFile(thumbDir / (it.thumb & ".err"))   # retry earlier failures
        manifest.add %*[it.thumb, it.path]
      let manifestPath = thumbDir / ("job-" & $id & ".json")
      writeFile(manifestPath, $manifest)
      job.worker = startProcess("python3", args = [script, manifestPath, thumbDir],
                                options = {poUsePath, poParentStreams})
    except CatchableError as e:
      logError("sorter", "cannot start thumbnail worker: " & e.msg)
      for it in job.items.mitems: it.thumbState = tsFailed
      job.thumbCursor = job.items.len
      job.thumbError = "cannot start thumbnail worker: " & e.msg

proc thumbStates*(id: int, thumbDir: string): tuple[known, done: bool, states, error: string] =
  ## One char per item ("0" pending, "1" ready, "2" failed). The worker goes
  ## roughly in order, so only a window past the cursor is checked on disk.
  locked:
    if id notin jobs: return
    let job = jobs[id]
    result.known = true
    let gone = job.worker == nil or job.worker.peekExitCode != -1
    var i = job.thumbCursor
    var misses = 0
    var firstPending = -1
    while i < job.items.len and (gone or misses < thumbScanAhead):
      if job.items[i].thumbState == tsPending:
        let base = thumbDir / job.items[i].thumb
        if fileExists(base & ".jpg"): job.items[i].thumbState = tsReady
        elif fileExists(base & ".err"): job.items[i].thumbState = tsFailed
        else:
          inc misses
          if firstPending < 0: firstPending = i
      inc i
    job.thumbCursor = if firstPending >= 0: firstPending else: i
    if gone and job.worker != nil:
      let code = job.worker.peekExitCode
      job.worker.close()
      job.worker = nil
      if firstPending >= 0:
        for it in job.items.mitems:
          if it.thumbState == tsPending: it.thumbState = tsFailed
        job.thumbCursor = job.items.len
        job.thumbError = "thumbnail worker exited with code " & $code & " before finishing"
        logError("sorter", job.thumbError)
    result.done = job.thumbCursor >= job.items.len
    result.error = job.thumbError
    result.states = newStringOfCap(job.items.len)
    for it in job.items: result.states.add $it.thumbState

proc jobStatus*(id: int): JsonNode =
  ## nil when the job is unknown.
  locked:
    if id in jobs:
      var items = newJArray()
      for it in jobs[id].items:
        items.add %*{"status": $it.status, "label": it.label, "score": it.score, "error": it.error}
      result = %*{"running": jobs[id].running, "fatal": jobs[id].fatal, "items": items}

proc cancelJob*(id: int) =
  locked:
    if id in jobs: jobs[id].cancelled = true

proc prepareRun*(id: int, labels: seq[Label]): string =
  ## Marks the job running; returns an error message or "".
  locked:
    if id notin jobs: return "unknown job"
    if jobs[id].running: return "already running"
    if labels != jobs[id].labels:
      # Different labels invalidate earlier results (unmoved ones only).
      for it in jobs[id].items.mitems:
        if it.status in {isDone, isError}:
          it.status = isPending; it.label = ""; it.error = ""
    jobs[id].labels = labels
    jobs[id].running = true
    jobs[id].cancelled = false
    jobs[id].fatal = ""

proc runJob*(id: int, sorterUrl: string) {.async.} =
  ## Several requests stay in flight so the service can batch them on the GPU.
  var failures = 0
  var fatal = ""
  var next = 0
  var count = 0
  var labels: seq[Label]
  var captions: seq[string]
  locked:
    count = jobs[id].items.len
    labels = jobs[id].labels
  for l in labels: captions.add l.caption

  proc worker() {.async.} =
    while fatal.len == 0:
      let i = next
      if i >= count: break
      inc next
      var path, name = ""
      var skip, stop = false
      locked:
        skip = jobs[id].items[i].status in {isDone, isMoved}
        stop = jobs[id].cancelled
        path = jobs[id].items[i].path
        name = jobs[id].items[i].name
      if stop:
        next = count
        break
      if skip: continue
      var r = await classifyOne(sorterUrl, captions, path)
      if r.transport:
        await sleepAsync(500)
        r = await classifyOne(sorterUrl, captions, path)
      if r.err.len > 0:
        locked:
          jobs[id].items[i].status = isError
          jobs[id].items[i].error = r.err
        logWarn("sorter", name & ": " & r.err)
        if r.transport:
          inc failures
          if failures >= maxConsecutiveFailures:
            fatal = "stopped after repeated classifier failures: " & r.err
        continue
      failures = 0
      var best = 0
      for k in 1 ..< r.scores.len:
        if r.scores[k] > r.scores[best]: best = k
      locked:
        jobs[id].items[i].status = isDone
        jobs[id].items[i].label = labels[best].folder
        jobs[id].items[i].score = r.scores[best]
        jobs[id].items[i].error = ""

  try:
    var workers: seq[Future[void]]
    for _ in 1 .. classifierConcurrency: workers.add worker()
    await all(workers)
  except CatchableError as e:
    fatal = e.msg
  locked:
    jobs[id].fatal = fatal
    jobs[id].running = false

proc applyMoves*(id: int): tuple[ok: bool, moved, failed: int] =
  ## Per-item failures are recorded on the item and never stop the batch. Safe while
  ## labeling runs: only isDone items move, and runJob only touches pending ones.
  locked:
    if id notin jobs: return
    result.ok = true
    let folder = jobs[id].folder
    for item in jobs[id].items.mitems:
      if item.status != isDone: continue
      try:
        item.path = safeMove(item.path, categoryDir(folder, item.label))
        item.status = isMoved
        inc result.moved
      except CatchableError as e:
        item.error = "move failed: " & e.msg
        inc result.failed
        logError("sorter", item.name & ": " & item.error)
