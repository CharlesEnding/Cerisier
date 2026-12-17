(function () {
  const $ = (id) => document.getElementById(id);
  let job = null, names = [], timer = null;

  const post = (url, body) => fetch(url, {method: 'POST', body: JSON.stringify(body)}).then(r => r.json());
  const msg = (t) => { $('sort-msg').textContent = t; };

  let thumbs = [], thumbTimer = null, sigs = [];

  // Every tile exists from the start; thumbnails are filled in as the server
  // finishes them, in folder order, without any scrolling.
  function buildGrid() {
    const grid = $('sort-grid');
    const frag = document.createDocumentFragment();
    names.forEach((n, i) => {
      const d = document.createElement('div');
      d.className = 'sort-item';
      d.id = 'sort-item-' + i;
      const img = document.createElement('img');
      img.alt = '';
      const cap = document.createElement('div');
      cap.className = 'sort-cap';
      cap.textContent = n;
      const lab = document.createElement('div');
      lab.className = 'sort-label';
      d.append(img, cap, lab);
      frag.appendChild(d);
    });
    grid.replaceChildren(frag);
  }

  async function pollThumbs(forJob, shown) {
    clearTimeout(thumbTimer);
    let r;
    try { r = await fetch('/sort/thumbs/' + forJob).then(x => x.json()); }
    catch (e) { r = null; }
    if (forJob !== job) return;
    if (r && r.success) {
      const grid = $('sort-grid');
      let ready = 0, failed = 0;
      for (let i = 0; i < r.states.length; i++) {
        const st = r.states[i];
        if (st === '1') ready++; else if (st === '2') failed++;
        if (st === '0' || shown[i]) continue;
        shown[i] = true;
        const d = grid.children[i];
        if (st === '1') d.firstChild.src = '/sort/thumb/' + thumbs[i];
        else d.dataset.thumb = 'failed';
      }
      $('sort-thumbs').textContent = r.done
        ? (failed ? `${failed} images could not be read` : '') + (r.error ? ' — ' + r.error : '')
        : `loading previews ${ready + failed}/${names.length}`;
      if (r.done) return;
    }
    thumbTimer = setTimeout(() => pollThumbs(forJob, shown), 250);
  }

  function render(st) {
    let done = 0, err = 0, moved = 0;
    const grid = $('sort-grid');
    st.items.forEach((it, i) => {
      if (it.status === 'done') done++;
      if (it.status === 'moved') moved++;
      if (it.status === 'error' || (it.status === 'done' && it.error)) err++;
      // Only touch tiles whose state changed: there can be thousands.
      const sig = it.status + '|' + it.label + '|' + it.score + '|' + it.error;
      if (sigs[i] === sig) return;
      sigs[i] = sig;
      const d = grid.children[i];
      if (!d) return;
      d.dataset.status = it.status;
      let text = '';
      if (it.status === 'done' || it.status === 'moved') {
        text = `${it.label} (${(it.score * 100).toFixed(0)}%)` + (it.status === 'moved' ? ' ✓ moved' : '');
      } else if (it.error) text = it.error;
      d.lastChild.textContent = text;
    });
    const total = st.items.length;
    msg(`${done + moved}/${total} labeled, ${err} errors, ${moved} moved` + (st.running ? ' (running…)' : '') + (st.fatal ? ' — ' + st.fatal : ''));
    $('sort-start').disabled = st.running;
    $('sort-cancel').disabled = !st.running;
    $('sort-apply').disabled = done === 0;
    return st.running;
  }

  async function poll() {
    clearTimeout(timer);
    const st = await fetch('/sort/status/' + job).then(r => r.json());
    if (!st.success) return msg(st.error);
    if (render(st)) timer = setTimeout(poll, 700);
  }

  $('sort-scan').onclick = async () => {
    const r = await post('/sort/scan', {folder: $('sort-folder').value});
    if (!r.success) return msg(r.error);
    job = r.job; names = r.names; thumbs = r.thumbs; sigs = [];
    buildGrid();
    pollThumbs(job, []);
    msg(`${names.length} images in ${r.folder}`);
    $('sort-start').disabled = names.length === 0;
    $('sort-apply').disabled = true;
  };

  $('sort-start').onclick = async () => {
    const r = await post('/sort/start', {job, labels: $('sort-labels').value});
    if (!r.success) return msg(r.error);
    $('sort-start').disabled = true;
    poll();
  };

  $('sort-cancel').onclick = () => post('/sort/cancel', {job});

  $('sort-apply').onclick = async () => {
    if (!confirm('Move labeled images into category folders inside the source folder?')) return;
    const r = await post('/sort/apply', {job});
    if (!r.success) return msg(r.error);
    await poll();
    msg($('sort-msg').textContent + ` — this move: ${r.moved} moved, ${r.failed} failed`);
  };
})();
