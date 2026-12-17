## Image sorter page and JSON endpoints. Jobs live in memory; file paths come
## from the job (set at scan time), never from request parameters.

import std/[asyncdispatch, json, os, strutils, tables]
import prologue
import ./layout
import ./routes
import ../sorter/sorter
import ../log

var
  jobs: Table[int, SortJob]
  nextJobId: int

proc findJob(id: string): SortJob {.gcsafe.} =
  {.cast(gcsafe).}:
    try: jobs.getOrDefault(parseInt(id), nil) except ValueError: nil

proc jsonErr(msg: string, code = Http400): Response =
  jsonResponse(%*{"success": false, "error": msg}, code)

proc sortPage*(ctx: Context) {.async, gcsafe.} =
  let s = getState()
  let note = if s.cfg.sorterUrl.len == 0:
    "<p class=\"sort-warn\">No <code>sorter_url</code> configured; set it in config/cerisier.conf.</p>" else: ""
  let body = """<h1>Image sorter</h1>""" & note & """
<div id="sort-controls">
  <input id="sort-folder" type="text" size="50" placeholder="/path/to/images">
  <button id="sort-scan" type="button">Load folder</button>
</div>
<div id="sort-controls2">
  <textarea id="sort-labels" rows="3" cols="50" placeholder="Labels, comma or newline separated (e.g. cat, dog, landscape)"></textarea>
  <div>
    <button id="sort-start" type="button" disabled>Start labeling</button>
    <button id="sort-cancel" type="button" disabled>Stop</button>
    <button id="sort-apply" type="button" disabled>Move images into label folders</button>
  </div>
</div>
<p id="sort-msg"></p>
<div id="sort-grid"></div>
<script src="/static/sort.js"></script>"""
  resp htmlResponse(page("Image sorter", "/sort", body))

proc sortScan*(ctx: Context) {.async, gcsafe.} =
  var folder = parseJson(ctx.request.body){"folder"}.getStr("").strip()
  if folder.startsWith("~"): folder = expandTilde(folder)
  if folder.len == 0 or not dirExists(folder):
    resp jsonErr("not a directory: " & folder); return
  var job: SortJob
  try:
    job = SortJob(folder: absolutePath(folder), items: scanImages(folder))
  except CatchableError as e:
    resp jsonErr(e.msg); return
  {.cast(gcsafe).}:
    inc nextJobId
    job.id = nextJobId
    jobs[job.id] = job
  var names = newJArray()
  for it in job.items: names.add %it.name
  logInfo("sorter", "scanned " & job.folder & ": " & $job.items.len & " images")
  resp jsonResponse(%*{"success": true, "job": job.id, "folder": job.folder, "names": names})

proc sortImage*(ctx: Context) {.async, gcsafe.} =
  let job = findJob(ctx.getPathParams("job"))
  var idx = -1
  try: idx = parseInt(ctx.getPathParams("idx")) except ValueError: discard
  if job == nil or idx < 0 or idx >= job.items.len or not fileExists(job.items[idx].path):
    resp plainTextResponse("not found", Http404); return
  let p = job.items[idx].path
  await staticFileResponse(ctx, extractFilename(p), parentDir(p))

proc sortStart*(ctx: Context) {.async, gcsafe.} =
  let s = getState()
  let req = parseJson(ctx.request.body)
  let job = findJob($req{"job"}.getInt(-1))
  if job == nil: resp jsonErr("unknown job", Http404); return
  if job.running: resp jsonErr("already running", Http409); return
  if s.cfg.sorterUrl.len == 0: resp jsonErr("sorter_url is not configured"); return
  let labels = parseLabels(req{"labels"}.getStr(""))
  if labels.len < 2: resp jsonErr("enter at least two labels"); return
  if labels != job.labels:
    # Different labels invalidate earlier results (unmoved ones only).
    for it in job.items.mitems:
      if it.status in {isDone, isError}:
        it.status = isPending; it.label = ""; it.error = ""
  job.labels = labels
  job.running = true
  asyncCheck runJob(job, s.cfg.sorterUrl)
  resp jsonResponse(%*{"success": true})

proc sortCancel*(ctx: Context) {.async, gcsafe.} =
  let job = findJob($parseJson(ctx.request.body){"job"}.getInt(-1))
  if job != nil: job.cancelled = true
  resp jsonResponse(%*{"success": job != nil})

proc sortStatus*(ctx: Context) {.async, gcsafe.} =
  let job = findJob(ctx.getPathParams("job"))
  if job == nil: resp jsonErr("unknown job", Http404); return
  var items = newJArray()
  for it in job.items:
    items.add %*{"status": $it.status, "label": it.label, "score": it.score, "error": it.error}
  resp jsonResponse(%*{"success": true, "running": job.running, "fatal": job.fatal, "items": items})

proc sortApply*(ctx: Context) {.async, gcsafe.} =
  let job = findJob($parseJson(ctx.request.body){"job"}.getInt(-1))
  if job == nil: resp jsonErr("unknown job", Http404); return
  if job.running: resp jsonErr("wait for labeling to finish or stop it first", Http409); return
  let r = applyMoves(job)
  logInfo("sorter", "moved " & $r.moved & ", failed " & $r.failed)
  resp jsonResponse(%*{"success": true, "moved": r.moved, "failed": r.failed})
