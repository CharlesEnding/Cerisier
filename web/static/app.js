// Cerisier front-end (vanilla JS, no framework, no build step).
// Depends on /static/math.js and /static/rich.js (loaded by layout.nim).

// ---------------------------------------------------------------- helpers
function toggleSidebar() {
  document.body.classList.toggle('sidebar-collapsed');
}

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

// Flash the tab icon while any tool call awaits approval.
(function () {
  const link = document.querySelector('link[rel~="icon"]');
  if (!link) return;
  const icons = ['/static/favicon.png', '/static/favicon-alert.png'];
  let tick = 0;
  setInterval(() => {
    const pending = document.querySelector('.tool-call.pending');
    const want = pending ? icons[tick++ % 2] : icons[0];
    if (!pending) tick = 0;
    if (!link.href.endsWith(want)) link.href = want;
  }, 600);
})();
// Tool name -> argument shown in the summary line.
const TOOL_TARGET_ARG = {
  read_local_file: 'path', write_local_file: 'path', replace_text: 'path',
  list_dir: 'path', render_tree: 'path', search_files: 'path',
  read_file: 'name', write_file: 'name', write_tmp_file: 'name', check_installed: 'name',
  search_web: 'query', search_github: 'query', search_steam: 'query', search_youtube: 'query',
  read_webpage: 'url', list_python_packages: 'names', done: 'reason',
};

function toolTarget(name, argsJson) {
  const key = TOOL_TARGET_ARG[name];
  if (!key) return '';
  try {
    const p = JSON.parse(argsJson || '{}')[key];
    if (Array.isArray(p)) return p.length ? ' ' + p.join(', ') : '';
    return typeof p === 'string' && p ? ' ' + p : '';
  } catch (_) { return ''; }
}

// ---------------------------------------------------------------- tool card
// The args and result slots of a tool-call card are rendered by the views
// registry in web/static/views.js (see window.CerisierViews).

// The args slot of a tool-call card, rendered by the views registry (web/static/views.js).
// Wrap `html` and return a fragment of ALL its children. A rendered slot can be
// several sibling top-level elements (a table emits header + meta + table); keeping
// only w.firstChild would drop everything after the first element.
function unwrap(w) {
  const frag = document.createDocumentFragment();
  while (w.firstChild) frag.appendChild(w.firstChild);
  return frag;
}

function toolCallBody(name, argsJson) {
  const w = el('div', '');
  w.innerHTML = (window.CerisierViews ? window.CerisierViews.renderArgs(name, argsJson || '') : '');
  return unwrap(w);
}
// Append either a DOM node or a DocumentFragment to `parent`.
function appendNode(parent, node) {
  if (node) parent.appendChild(node);
}
// Render a tool result into a DOM node via the views registry, capturing a
// search_* payload so the assistant's [[search:SOURCE]] directive can expand into cards.
function renderResultNode(name, result, status) {
  const w = el('div', '');
  w.innerHTML = window.CerisierViews ? window.CerisierViews.renderResult(name || '', result || '', status || '') : '';
  return unwrap(w);
}

function humanSize(n) {
  if (n == null) return '';
  if (n < 1024) return n + ' B';
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
  return (n / 1024 / 1024).toFixed(1) + ' MB';
}

// Remove <tool_call>…</tool_call> blocks (and a trailing, still-streaming one)
// from text shown to the user. Mirrors stripToolCalls in toolcalls.nim.
function stripToolCalls(text) {
  let out = text.replace(/<tool_call>[\s\S]*?<\/tool_call>/g, '');
  const open = out.indexOf('<tool_call>');
  if (open >= 0) out = out.slice(0, open);
  return out.trim();
}

// Show each <time datetime> under `root` in the browser's local time.
function fillTimes(root) {
  root.querySelectorAll('time.msg-time').forEach((t) => {
    const d = new Date(t.dateTime);
    if (!isNaN(d)) t.textContent = d.toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' });
  });
}

// A timestamp element for "now", already filled in.
function timeEl(extraClass) {
  const t = el('time', 'msg-time' + (extraClass ? ' ' + extraClass : ''));
  t.dateTime = new Date().toISOString();
  t.textContent = new Date().toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' });
  return t;
}

function richInto(node, text) {
  node.innerHTML = window.CerisierRich ? window.CerisierRich.render(text) : '';
  if (!window.CerisierRich) node.textContent = text;
}

function copyText(t) {
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(t);
  return new Promise((resolve) => {
    const ta = document.createElement('textarea');
    ta.value = t;
    ta.style.cssText = 'position:fixed;opacity:0';
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand('copy'); } catch (_) { /* ignore */ }
    ta.remove();
    resolve();
  });
}

function fileChip(f) {
  const url = f.url || `/files/${f.id}`;
  const a = el('a', 'file-chip');
  a.href = url;
  if ((f.mime || '').startsWith('image/')) {
    a.classList.add('file-image');
    a.target = '_blank';
    const img = el('img');
    img.src = url;
    img.alt = f.name;
    a.appendChild(img);
    a.appendChild(el('span', '', f.name));
  } else {
    a.download = f.name;
    a.textContent = `📄 ${f.name}` + (f.size != null ? ` (${humanSize(f.size)})` : '');
  }
  return a;
}

// ---------------------------------------------------------------- chat page
// Only this page updates in place; every other page is a normal page load.
function connectChat(conversationId) {
  const log = document.getElementById('chat-log');
  if (!log) return;
  const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const ws = new WebSocket(`${proto}//${location.host}/ws/chat/${conversationId}`);

  const form = document.getElementById('chat-form');
  const input = document.getElementById('chat-input');
  const sendBtn = form ? form.querySelector('button[type="submit"]') : null;
  const stopBtn = document.getElementById('stop-btn');
  const attachBtn = document.getElementById('attach-btn');
  const fileInput = document.getElementById('file-input');
  const attachBox = document.getElementById('attachments');
  const noteBox = document.getElementById('compose-note');
  const todoBox = document.getElementById('todo-widget');
  const compose = document.getElementById('chat-compose');

  let container = log;     // where new live events go (switches into a sub-agent block)
  let stream = null;       // current streaming assistant bubble: {div, text, raf}
  let reasoning = null;    // current reasoning block: {details, body}
  let sub = null;          // active sub-agent block: {details, body, status}
  let attachments = [];    // composer attachments: {name, size, mime, id, status}
  let todoCollapsed = false;
  let noteTimer = 0;

  // ---- scrolling: only follow the stream if the user is already at the bottom
  function nearBottom() { return log.scrollHeight - log.scrollTop - log.clientHeight < 120; }
  function withScroll(fn) {
    const pin = nearBottom();
    fn();
    if (pin) log.scrollTop = log.scrollHeight;
  }

  function note(msg) {
    if (!noteBox) return;
    noteBox.textContent = msg;
    clearTimeout(noteTimer);
    if (msg) noteTimer = setTimeout(() => { noteBox.textContent = ''; }, 4000);
  }

  function setGenerating(isGenerating) {
    if (stopBtn) stopBtn.style.display = isGenerating ? '' : 'none';
    if (input) input.disabled = isGenerating;
    if (sendBtn) sendBtn.disabled = isGenerating;
    if (attachBtn) attachBtn.disabled = isGenerating;
    if (!isGenerating && input) input.focus();
  }

  // ---- streaming bubbles ------------------------------------------------
  function pushStream(tok) {
    if (!stream) {
      const div = el('div', 'msg assistant md');
      container.appendChild(div);
      stream = { div, text: '', raf: 0 };
    }
    const s = stream;
    s.text += tok;
    if (!s.raf) {
      s.raf = requestAnimationFrame(() => {
        s.raf = 0;
        withScroll(() => richInto(s.div, stripToolCalls(s.text)));
      });
    }
  }
  // keep: leave the bubble in place (rendered); otherwise drop it
  function finishStream(keep) {
    if (!stream) return;
    const s = stream;
    stream = null;
    if (s.raf) cancelAnimationFrame(s.raf);
    const visible = stripToolCalls(s.text);
    if (keep && visible) { richInto(s.div, visible); s.div.after(timeEl('assistant-time')); }
    else s.div.remove();
  }
  function pushReasoning(tok) {
    if (!reasoning) {
      const details = el('details', 'reasoning');
      details.open = true; // visible while actively reasoning
      details.appendChild(el('summary', '', 'Reasoning'));
      const body = el('div');
      details.appendChild(body);
      container.appendChild(details);
      reasoning = { details, body };
    }
    reasoning.body.textContent += tok;
  }
  function finishReasoning() {
    if (!reasoning) return;
    reasoning.details.open = false;
    reasoning = null;
  }

  // ---- todo widget ------------------------------------------------------
  function renderTodos(items) {
    if (!todoBox) return;
    todoBox.textContent = '';
    if (!items || !items.length) { todoBox.style.display = 'none'; return; }
    todoBox.style.display = '';
    const done = items.filter((i) => i.status === 'completed').length;
    const head = el('div', 'todo-head');
    head.appendChild(el('span', 'todo-title', `Todo ${done}/${items.length}`));
    const bar = el('div', 'todo-bar');
    const fill = el('div');
    fill.style.width = Math.round((done / items.length) * 100) + '%';
    bar.appendChild(fill);
    head.appendChild(bar);
    const toggle = el('button', 'todo-btn', todoCollapsed ? '▸' : '▾');
    toggle.type = 'button';
    toggle.title = todoCollapsed ? 'Expand' : 'Collapse';
    toggle.addEventListener('click', () => { todoCollapsed = !todoCollapsed; renderTodos(items); });
    head.appendChild(toggle);
    const clear = el('button', 'todo-btn', '✕');
    clear.type = 'button';
    clear.title = 'Clear list';
    clear.addEventListener('click', () => {
      fetch(`/chat/${conversationId}/todos/clear`, { method: 'POST' }).catch(() => {});
      renderTodos([]);
    });
    head.appendChild(clear);
    todoBox.appendChild(head);
    if (!todoCollapsed) {
      const ul = el('ul', 'todo-list');
      for (const it of items) {
        const li = el('li', 'todo-item ' + it.status);
        li.appendChild(el('span', 'todo-box', it.status === 'completed' ? '☑' : it.status === 'in_progress' ? '▶' : '☐'));
        li.appendChild(el('span', 'todo-text', it.content));
        ul.appendChild(li);
      }
      todoBox.appendChild(ul);
    }
  }
  try { renderTodos(JSON.parse((todoBox && todoBox.dataset.todos) || '[]')); } catch (_) { renderTodos([]); }

  // ---- tool call cards --------------------------------------------------
  // After a reload, calls still waiting on an answer are rendered without a result;
  // the server re-sends their live prompt, so drop the stale copies.
  function dropAwaiting() {
    log.querySelectorAll('.tool-call.awaiting').forEach((d) => d.remove());
  }

  function showToolPending(data) {
    dropAwaiting();
    const details = el('details', 'tool-call pending');
    details.open = true;
    details.dataset.toolCallId = data.id;
    details.appendChild(el('summary', '', `Tool call: ${data.name}${toolTarget(data.name, data.args)}`));
    appendNode(details, toolCallBody(data.name, data.args));
    // Special UI for ask_question: show a text field for the answer instead of approve/deny.
    if (data.name === 'ask_question') {
      let question = '';
      try { question = JSON.parse(data.args || '{}').question || ''; } catch (_) {}
      const field = el('div', 'tool-call-question');
      const label = el('label', 'tool-call-question-label');
      label.textContent = question || 'Your answer:';
      field.appendChild(label);
      const answerInput = el('input', 'tool-call-question-input');
      answerInput.type = 'text';
      answerInput.placeholder = 'Type your answer…';
      answerInput.autocomplete = 'off';
      field.appendChild(answerInput);
      const submitBtn = el('button', '', 'Submit');
      submitBtn.type = 'button';
      const resolveQuestion = () => {
        const ans = answerInput.value.trim() || '(no answer)';
        ws.send(JSON.stringify({ type: 'tool_call_answer', id: data.id, answer: ans }));
        details.className = 'tool-call pending-resolved';
        field.remove();
        details.appendChild(el('div', 'tool-call-note', `(answered: ${ans} — waiting for result)`));
      };
      submitBtn.addEventListener('click', resolveQuestion);
      answerInput.addEventListener('keydown', (e) => {
        if (e.key !== 'Enter') return;
        e.preventDefault();
        resolveQuestion();
      });
      field.appendChild(submitBtn);
      details.appendChild(field);
      container.appendChild(details);
      return;
    }
    const btns = el('div', 'tool-call-actions');
    // Small optional field the user can fill with a reason before denying; the
    // server folds it into the tool's error result so the model can read the
    // *why* and change course. Approve never reads it.
    const reasonInput = el('input', 'tool-call-deny-reason');
    reasonInput.type = 'text';
    reasonInput.placeholder = 'reason for denying (optional)';
    reasonInput.autocomplete = 'off';
    const resolvePending = (label, reason) => {
      details.className = 'tool-call pending-resolved';
      btns.remove();
      details.appendChild(el('div', 'tool-call-note',
        `(${label.toLowerCase()}${reason ? ': ' + reason : ''} — waiting for result)`));
    };
    const mkBtn = (label, msgType, always) => {
      const b = el('button', '', label);
      b.type = 'button';
      b.addEventListener('click', () => {
        const payload = { type: msgType, id: data.id, always };
        if (msgType === 'tool_call_deny') payload.reason = reasonInput.value.trim();
        ws.send(JSON.stringify(payload));
        resolvePending(label, payload.reason);
      });
      return b;
    };
    btns.appendChild(mkBtn('Approve', 'tool_call_approve', false));
    if (data.name !== 'run_command') btns.appendChild(mkBtn('Approve always for this chat', 'tool_call_approve', true));
    btns.appendChild(mkBtn('Deny', 'tool_call_deny', false));
    btns.appendChild(mkBtn('Deny always', 'tool_call_deny', true));
    btns.appendChild(reasonInput);
    // Enter in the field = a quick "Deny" carrying whatever reason was typed.
    reasonInput.addEventListener('keydown', (e) => {
      if (e.key !== 'Enter') return;
      e.preventDefault();
      const reason = reasonInput.value.trim();
      ws.send(JSON.stringify({ type: 'tool_call_deny', id: data.id, always: false, reason }));
      resolvePending('Deny', reason);
    });
    const killBtn = el('button', 'tool-call-kill', 'Kill');
    killBtn.type = 'button';
    killBtn.addEventListener('click', () => ws.send(JSON.stringify({ type: 'tool_call_kill', id: data.id })));
    btns.appendChild(killBtn);
    details.appendChild(btns);
    container.appendChild(details);
  }

  function showToolResult(data) {
    const existing = log.querySelector(`[data-tool-call-id="${data.id}"]`);
    const parent = existing ? existing.parentNode : container;
    if (existing) existing.remove();
    const details = el('details', 'tool-call result ' + data.status);
    if (data.status !== 'succeeded') details.open = true; // timeouts, denials and failures must not hide in a collapsed card
    details.appendChild(el('summary', '', `Tool call${data.name ? ': ' + data.name + toolTarget(data.name, data.args) : ''} (${data.status})`));
    if (data.args) appendNode(details, toolCallBody(data.name, data.args));
    // Render the result via the views registry (drop the {ok,data} envelope; the card's
    // border colour already conveys success vs failure). The registry also captures a
    // search_* payload so the assistant's [[search:SOURCE]] directive can expand into cards.
    appendNode(details, renderResultNode(data.name, data.result, data.status));
    parent.appendChild(details);
    // Files produced by a tool (write_file) get a download chip.
    try {
      const d = JSON.parse(data.result || '{}').data || {};
      if (d.file) parent.appendChild(el('div', 'attachments')).appendChild(fileChip(d.file));
    } catch (_) { /* not JSON */ }
  }

  // ---- sub-agent blocks -------------------------------------------------
  function startSubAgent(data) {
    finishStream(true);
    finishReasoning();
    const details = el('details', 'subagent');
    details.open = true;
    const summary = el('summary');
    const task = (data.task || '').replace(/\s+/g, ' ');
    summary.appendChild(el('span', 'subagent-label', 'Sub-agent: '));
    summary.appendChild(el('span', 'subagent-task', task.length > 90 ? task.slice(0, 90) + '…' : task));
    const status = el('span', 'subagent-status', 'running…');
    summary.appendChild(status);
    details.appendChild(summary);
    const body = el('div', 'subagent-body');
    body.appendChild(el('div', 'msg user', data.task || ''));
    details.appendChild(body);
    container.appendChild(details);
    sub = { details, body, status };
    container = body;
  }
  function endSubAgent(data) {
    finishStream(true);
    finishReasoning();
    if (sub) {
      sub.status.textContent = data.ok ? 'done' : 'failed';
      sub.status.className = 'subagent-status ' + (data.ok ? 'ok' : 'bad');
      sub.details.open = false;
    }
    sub = null;
    container = log;
  }

  // ---- incoming events --------------------------------------------------
  ws.onmessage = (ev) => handleMessage(JSON.parse(ev.data));

  function handleMessage(data) {
    switch (data.type) {
      case 'batch':
        withScroll(() => { for (const item of data.items) handleMessage(item); });
        return;
      case 'reasoning_token':
      case 'subagent_reasoning':
        pushReasoning(data.content);
        return;
      case 'assistant_token':
      case 'subagent_token':
        finishReasoning();
        pushStream(data.content);
        return;
      case 'subagent_start': startSubAgent(data); return;
      case 'subagent_end': endSubAgent(data); return;
      case 'tool_call_pending':
        finishStream(true); finishReasoning();
        showToolPending(data);
        return;
      case 'tool_call_result':
        finishStream(true); finishReasoning();
        showToolResult(data);
        return;
      case 'todo_update': renderTodos(data.items); return;
      case 'turn_active': dropAwaiting(); setGenerating(true); return;
      case 'usage': renderCtxMeter(data.used, data.ctx); return;
      case 'auto_continue': {
        const div = el('div', 'msg auto-continue', data.content);
        log.appendChild(div);
        log.scrollTop = log.scrollHeight;
        return;
      }
      case 'title_updated': {
        const t = document.getElementById('chat-title');
        if (t) t.textContent = data.title;
        return;
      }
      case 'error': {
        finishStream(false);
        finishReasoning();
        if (sub) endSubAgent({ ok: false });
        const div = el('div', 'msg error', data.content);
        log.appendChild(div);
        log.scrollTop = log.scrollHeight;
        setGenerating(false);
        return;
      }
      case 'assistant_message': {
        finishStream(false);
        finishReasoning();
        if (sub) endSubAgent({ ok: false });
        setGenerating(false);
        if (data.content) {
          const div = el('div', 'msg assistant md');
          richInto(div, data.content);
          log.appendChild(div);
          log.appendChild(timeEl('assistant-time'));
          log.scrollTop = log.scrollHeight;
        }
        return;
      }
      default:
        appendEvent(log, data);
    }
  }

  ws.onclose = () => {
    setGenerating(false);
    log.appendChild(el('div', 'msg error', '(disconnected — reload the page to reconnect)'));
  };

  // ---- initial history render ------------------------------------------
  // Render server-rendered history tool cards via the views registry. Runs
  // before the [data-md] rich pass below, so it can seed window.CERISIER_SEARCH_RESULTS
  // for [[search:SOURCE]] directives and turn replace_text args into a diff.
  if (window.CerisierViews) window.CerisierViews.processReload(log);
  log.querySelectorAll('[data-md]').forEach((node) => {
    richInto(node, node.textContent);
    node.removeAttribute('data-md');
  });
  fillTimes(log);
  log.scrollTop = log.scrollHeight;

  log.addEventListener('click', (e) => {
    const btn = e.target.closest('.copy-btn');
    if (!btn) return;
    const code = btn.closest('.codeblock').querySelector('pre code');
    copyText(code.textContent).then(() => {
      btn.textContent = 'Copied';
      setTimeout(() => { btn.textContent = 'Copy'; }, 1200);
    });
  });

  // ---- composer: textarea (Enter sends, Shift+Enter = newline) ----------
  function autosize() {
    if (!input) return;
    input.style.height = 'auto';
    input.style.height = Math.min(input.scrollHeight, 220) + 'px';
  }

  function addUserMessage(text, files) {
    withScroll(() => {
      const div = el('div', 'msg user');
      if (text) div.appendChild(document.createTextNode(text));
      if (files.length) {
        const box = el('div', 'attachments');
        files.forEach((f) => box.appendChild(fileChip(f)));
        div.appendChild(box);
      }
      div.appendChild(timeEl());
      log.appendChild(div);
    });
    log.scrollTop = log.scrollHeight;
  }

  function sendMessage() {
    if (!input || input.disabled) return;
    if (attachments.some((a) => a.status === 'uploading')) { note('Wait for uploads to finish…'); return; }
    const ready = attachments.filter((a) => a.status === 'ready');
    const text = input.value;
    if (!text.trim() && !ready.length) return;
    if (ws.readyState !== WebSocket.OPEN) { note('Not connected to the server.'); return; }
    ws.send(JSON.stringify({ type: 'user_message', content: text, files: ready.map((a) => a.id) }));
    addUserMessage(text, ready);
    input.value = '';
    attachments = [];
    renderAttachments();
    autosize();
    setGenerating(true);
  }

  if (input) {
    input.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
        e.preventDefault();
        sendMessage();
      }
    });
    input.addEventListener('input', autosize);
    input.addEventListener('paste', (e) => {
      const cd = e.clipboardData;
      if (cd && cd.files && cd.files.length && !cd.getData('text/plain')) {
        e.preventDefault();
        addFiles(cd.files);
      }
    });
    autosize();
  }
  if (form) form.addEventListener('submit', (e) => { e.preventDefault(); sendMessage(); });
  if (stopBtn) stopBtn.addEventListener('click', () => ws.send(JSON.stringify({ type: 'cancel_generation' })));

  // ---- attachments --------------------------------------------------------
  function renderAttachments() {
    if (!attachBox) return;
    attachBox.textContent = '';
    attachments.forEach((a, idx) => {
      const chip = el('span', 'attach-chip ' + a.status);
      chip.appendChild(el('span', 'attach-name', a.name));
      const state = a.status === 'uploading' ? ' …' : a.status === 'error' ? ' ⚠ ' + (a.error || 'failed') : ' (' + humanSize(a.size) + ')';
      chip.appendChild(el('small', '', state));
      const rm = el('button', 'attach-remove', '✕');
      rm.type = 'button';
      rm.title = 'Remove';
      rm.addEventListener('click', () => { attachments.splice(idx, 1); renderAttachments(); });
      chip.appendChild(rm);
      attachBox.appendChild(chip);
    });
  }

  async function uploadFile(file) {
    const item = { name: file.name || 'file', size: file.size, mime: file.type || '', id: null, status: 'uploading' };
    attachments.push(item);
    renderAttachments();
    try {
      const url = `/chat/${conversationId}/upload?name=${encodeURIComponent(item.name)}&type=${encodeURIComponent(item.mime)}`;
      const r = await fetch(url, { method: 'POST', headers: { 'Content-Type': 'application/octet-stream' }, body: file });
      const data = await r.json();
      if (!data.success) throw new Error(data.error || 'upload failed');
      Object.assign(item, data.file, { status: 'ready' });
    } catch (e) {
      item.status = 'error';
      item.error = String((e && e.message) || e);
    }
    renderAttachments();
  }
  function addFiles(list) { Array.from(list).forEach(uploadFile); }

  if (attachBtn && fileInput) {
    attachBtn.addEventListener('click', () => fileInput.click());
    fileInput.addEventListener('change', () => { addFiles(fileInput.files); fileInput.value = ''; });
  }
  [log, compose].forEach((zone) => {
    if (!zone) return;
    zone.addEventListener('dragover', (e) => { e.preventDefault(); zone.classList.add('dragging'); });
    zone.addEventListener('dragleave', () => zone.classList.remove('dragging'));
    zone.addEventListener('drop', (e) => {
      e.preventDefault();
      zone.classList.remove('dragging');
      if (e.dataTransfer && e.dataTransfer.files.length) addFiles(e.dataTransfer.files);
    });
  });

  // ---- context meter ------------------------------------------------------
  const ctxMeter = document.getElementById('ctx-meter');
  function fmtTokens(n) { return n >= 1000 ? (n / 1000).toFixed(n >= 10000 ? 0 : 1) + 'k' : String(n); }
  function renderCtxMeter(used, max) {
    if (!ctxMeter) return;
    ctxMeter.dataset.used = used;
    ctxMeter.dataset.ctx = max;
    const pct = max > 0 ? Math.round((used / max) * 100) : 0;
    ctxMeter.textContent = max > 0 ? `Context: ${fmtTokens(used)} / ${fmtTokens(max)} (${pct}%)` : `Context: ${fmtTokens(used)}`;
    ctxMeter.classList.toggle('warn', pct >= 75 && pct < 90);
    ctxMeter.classList.toggle('crit', pct >= 90);
  }
  if (ctxMeter) renderCtxMeter(Number(ctxMeter.dataset.used) || 0, Number(ctxMeter.dataset.ctx) || 0);

  // ---- model switching ----------------------------------------------------
  const modelSelect = document.getElementById('model-select');
  if (modelSelect) {
    let previousValue = modelSelect.value;
    const fail = (msg) => {
      modelSelect.disabled = false;
      modelSelect.value = previousValue;
      log.appendChild(el('div', 'msg error', msg));
      log.scrollTop = log.scrollHeight;
    };
    modelSelect.addEventListener('change', () => {
      const requested = modelSelect.value;
      modelSelect.disabled = true;
      fetch(`/chat/${conversationId}/model`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ model: requested }),
      })
        .then((r) => r.json())
        .then((data) => {
          if (!data.success) { fail(`Failed to switch model: ${data.error || 'unknown error'}`); return; }
          previousValue = requested;
          modelSelect.disabled = false;
          renderCtxMeter(0, data.ctx || 0);
        })
        .catch((err) => fail(`Failed to switch model: ${err}`));
    });
  }

  // ---- thinking effort ----------------------------------------------------
  const effortSelect = document.getElementById('effort-select');
  if (effortSelect) {
    let previousEffort = effortSelect.value;
    effortSelect.addEventListener('change', () => {
      const requested = effortSelect.value;
      fetch(`/chat/${conversationId}/effort`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ effort: requested }),
      })
        .then((r) => r.json())
        .then((data) => {
          if (!data.success) throw new Error(data.error || 'unknown error');
          previousEffort = requested;
        })
        .catch((err) => {
          effortSelect.value = previousEffort;
          note(`Failed to set effort: ${err.message || err}`);
        });
    });
  }

  // ---- working directory --------------------------------------------------
  const workdirInput = document.getElementById('workdir-input');
  const workdirSave = document.getElementById('workdir-save');
  if (workdirInput && workdirSave) {
    const applyWorkdir = () => {
      const value = workdirInput.value.trim();
      fetch(`/chat/${conversationId}/workdir`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ working_dir: value }),
      })
        .then((r) => r.json())
        .then((data) => {
          if (!data.success) { note(`Failed to set working dir: ${data.error || 'unknown error'}`); return; }
          workdirInput.value = data.working_dir || '';
          note(value ? `Working directory set to ${value}` : 'Working directory cleared');
        })
        .catch((err) => note(`Failed to set working dir: ${err}`));
    };
    workdirSave.addEventListener('click', applyWorkdir);
    workdirInput.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') { e.preventDefault(); applyWorkdir(); }
    });
  }

  // ---- auto mode toggle ----------------------------------------------------
  const autoToggle = document.getElementById('auto-toggle');
  if (autoToggle) {
    autoToggle.addEventListener('change', () => {
      const auto = autoToggle.checked;
      fetch(`/chat/${conversationId}/auto`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ auto }),
      })
        .then((r) => r.json())
        .then((data) => {
          if (!data.success) { autoToggle.checked = !auto; note(`Failed to set auto mode: ${data.error || 'unknown error'}`); return; }
          note(auto ? 'Auto mode enabled' : 'Auto mode disabled');
        })
        .catch((err) => { autoToggle.checked = !auto; note(`Failed to set auto mode: ${err}`) });
    });
  }
}

// ---------------------------------------------------------------- models page
// Load/unload only exist when the server runs with model_management=true. A
// successful POST means "request accepted", so poll until the status changes.
const MODEL_POLL_INTERVAL_MS = 1000;

function pollModelOutcome(model, isLoad, msgSpan, btn) {
  const tick = () => {
    fetch('/models/status.json').then((r) => r.json()).catch(() => null).then((modelsStatus) => {
      if (modelsStatus && modelsStatus.success) {
        const entry = modelsStatus.models.find((m) => m.id === model);
        const status = entry ? entry.status : null;
        if (isLoad && status === 'loaded') { location.reload(); return; }
        if (!isLoad && (status === 'unloaded' || !entry)) { location.reload(); return; }
      }
      setTimeout(tick, MODEL_POLL_INTERVAL_MS);
    });
  };
  setTimeout(tick, MODEL_POLL_INTERVAL_MS);
}

function initModelsPage() {
  const table = document.getElementById('models-table');
  if (!table) return;
  table.addEventListener('click', (e) => {
    const btn = e.target.closest('.load-btn, .unload-btn');
    if (!btn) return;
    const model = btn.dataset.model;
    const isLoad = btn.classList.contains('load-btn');
    const row = document.getElementById(`model-row-${model}`);
    const msgSpan = row ? row.querySelector('.model-msg') : null;
    btn.disabled = true;
    if (msgSpan) msgSpan.textContent = isLoad ? 'loading…' : 'unloading…';
    fetch(isLoad ? '/models/load' : '/models/unload', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ model }),
    })
      .then((r) => r.json())
      .then((data) => {
        if (data.success) {
          pollModelOutcome(model, isLoad, msgSpan, btn);
        } else {
          btn.disabled = false;
          if (msgSpan) msgSpan.textContent = `error: ${data.error || 'unknown error'}`;
        }
      })
      .catch((err) => {
        btn.disabled = false;
        if (msgSpan) msgSpan.textContent = `error: ${err}`;
      });
  });
}

document.addEventListener('DOMContentLoaded', initModelsPage);

// Fallback renderer for event types without a dedicated handler.
function appendEvent(log, data) {
  const div = document.createElement('div');
  switch (data.type) {
    case 'user_message':
      div.className = 'msg user';
      div.textContent = data.content;
      break;
    case 'sub_conversation':
      div.className = 'sub-conversation';
      div.textContent = `[sub-conversation] ${data.summary}`;
      break;
    default:
      div.textContent = JSON.stringify(data);
  }
  log.appendChild(div);
  log.scrollTop = log.scrollHeight;
}
