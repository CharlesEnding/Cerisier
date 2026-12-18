## Image sorter page and JSON endpoints. Jobs live in memory; file paths come
## from the job (set at scan time), never from request parameters.

import std/[asyncdispatch, json, os, strutils]
import prologue
import ./layout
import ./routes
import ../sorter/sorter
import ../log

proc toId(s: string): int =
  try: parseInt(s) except ValueError: -1

proc jsonErr(msg: string, code = Http400): Response =
  jsonResponse(%*{"success": false, "error": msg}, code)

proc thumbDir(s: AppState): string = s.dataDir / "thumbs"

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
  <textarea id="sort-labels" rows="6" cols="70" placeholder="One category per line as folder: description (e.g. cats: a close-up photo of a cat). Repeat a folder on several lines to give it several descriptions. A bare word like cat also works."></textarea>
  <div>
    <button id="sort-start" type="button" disabled>Start labeling</button>
    <button id="sort-cancel" type="button" disabled>Stop</button>
    <button id="sort-apply" type="button" disabled>Move images into label folders</button>
  </div>
</div>
<p id="sort-msg"></p>
<p id="sort-thumbs"></p>
<div id="sort-grid"></div>
<script src="/static/sort.js"></script>"""
  resp htmlResponse(page("Image sorter", "/sort", body))

proc sortScan*(ctx: Context) {.async, gcsafe.} =
  var folder = parseJson(ctx.request.body){"folder"}.getStr("").strip()
  if folder.startsWith("~"): folder = expandTilde(folder)
  if folder.len == 0 or not dirExists(folder):
    resp jsonErr("not a directory: " & folder); return
  var items: seq[SortItem]
  var absFolder = ""
  try:
    absFolder = absolutePath(folder)
    items = scanImages(folder)
  except CatchableError as e:
    resp jsonErr(e.msg); return
  let s = getState()
  let id = newJob(absFolder, items)
  startThumbs(id, thumbDir(s), s.cfg.toolsDir / "scripts" / "sorter_thumbs.py")
  var names, thumbs = newJArray()
  for it in items:
    names.add %it.name
    thumbs.add %it.thumb
  logInfo("sorter", "scanned " & absFolder & ": " & $items.len & " images")
  resp jsonResponse(%*{"success": true, "job": id, "folder": absFolder, "names": names, "thumbs": thumbs})

proc sortThumbs*(ctx: Context) {.async, gcsafe.} =
  let r = thumbStates(toId(ctx.getPathParams("job")), thumbDir(getState()))
  if not r.known: resp jsonErr("unknown job", Http404); return
  resp jsonResponse(%*{"success": true, "states": r.states, "done": r.done, "error": r.error})

proc sortThumb*(ctx: Context) {.async, gcsafe.} =
  ## The key names the image's path, mtime and size, so it can be cached forever.
  let key = ctx.getPathParams("key")
  if key.len != 16 or not key.allCharsInSet(HexDigits):
    resp plainTextResponse("not found", Http404); return
  try:
    resp initResponse(HttpVer11, Http200, [("Content-Type", "image/jpeg"),
      ("Cache-Control", "max-age=31536000, immutable")], readFile(thumbDir(getState()) / (key & ".jpg")))
  except CatchableError:
    resp plainTextResponse("not found", Http404)

proc sortStart*(ctx: Context) {.async, gcsafe.} =
  let s = getState()
  let req = parseJson(ctx.request.body)
  let id = req{"job"}.getInt(-1)
  if s.cfg.sorterUrl.len == 0: resp jsonErr("sorter_url is not configured"); return
  let labels = parseLabels(req{"labels"}.getStr(""))
  if folderCount(labels) < 2: resp jsonErr("enter labels for at least two folders"); return
  let err = prepareRun(id, labels)
  if err.len > 0: resp jsonErr(err, Http409); return
  asyncCheck runJob(id, s.cfg.sorterUrl)
  resp jsonResponse(%*{"success": true})

proc sortCancel*(ctx: Context) {.async, gcsafe.} =
  cancelJob(parseJson(ctx.request.body){"job"}.getInt(-1))
  resp jsonResponse(%*{"success": true})

proc sortStatus*(ctx: Context) {.async, gcsafe.} =
  let st = jobStatus(toId(ctx.getPathParams("job")))
  if st == nil: resp jsonErr("unknown job", Http404); return
  st["success"] = %true
  resp jsonResponse(st)

proc sortApply*(ctx: Context) {.async, gcsafe.} =
  let r = applyMoves(parseJson(ctx.request.body){"job"}.getInt(-1))
  if not r.ok: resp jsonErr("unknown job", Http409); return
  logInfo("sorter", "moved " & $r.moved & ", failed " & $r.failed)
  resp jsonResponse(%*{"success": true, "moved": r.moved, "failed": r.failed})
