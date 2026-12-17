(function () {
  const $ = (id) => document.getElementById(id);
  let job = null, names = [], timer = null;

  const post = (url, body) => fetch(url, {method: 'POST', body: JSON.stringify(body)}).then(r => r.json());
  const msg = (t) => { $('sort-msg').textContent = t; };

  function buildGrid() {
    const grid = $('sort-grid');
    grid.innerHTML = '';
    names.forEach((n, i) => {
      const d = document.createElement('div');
      d.className = 'sort-item';
      d.id = 'sort-item-' + i;
      const img = document.createElement('img');
      img.loading = 'lazy';
      img.src = `/sort/img/${job}/${i}`;
      const cap = document.createElement('div');
      cap.className = 'sort-cap';
      cap.textContent = n;
      const lab = document.createElement('div');
      lab.className = 'sort-label';
      d.append(img, cap, lab);
      grid.appendChild(d);
    });
  }

  function render(st) {
    let done = 0, err = 0, moved = 0;
    st.items.forEach((it, i) => {
      const d = $('sort-item-' + i);
      if (!d) return;
      const lab = d.querySelector('.sort-label');
      d.dataset.status = it.status;
      if (it.status === 'done' || it.status === 'moved') {
        lab.textContent = `${it.label} (${(it.score * 100).toFixed(0)}%)` + (it.status === 'moved' ? ' ✓ moved' : '');
      } else if (it.error) {
        lab.textContent = it.error;
      } else lab.textContent = '';
      if (it.status === 'done') done++;
      if (it.status === 'moved') moved++;
      if (it.status === 'error' || (it.status === 'done' && it.error)) err++;
    });
    const total = st.items.length;
    msg(`${done + moved}/${total} labeled, ${err} errors, ${moved} moved` + (st.running ? ' (running…)' : '') + (st.fatal ? ' — ' + st.fatal : ''));
    $('sort-start').disabled = st.running;
    $('sort-cancel').disabled = !st.running;
    $('sort-apply').disabled = st.running || done === 0;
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
    job = r.job; names = r.names;
    buildGrid();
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
