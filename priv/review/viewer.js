function element(tag, cls = '', text = '') {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text) node.textContent = text;
  return node;
}

function action(label, run, icon) {
  const button = icon ? iconButton(label, icon) : element('button', '', label);
  button.type = 'button';
  button.addEventListener('click', run);
  return button;
}

function human(name) {
  return name.replace(/[-_]/g, ' ').replace(/^./u, c => c.toUpperCase());
}

function section(rail, title) {
  const node = element('section');
  node.append(element('h2', '', title));
  rail.append(node);
  return node;
}

function clipping(stage, viewport) {
  const popover = element('div', 'clipping');
  const axis = element('select');
  axis.setAttribute('aria-label', 'Clipping plane');
  for (const key of ['off', 'x', 'y', 'z']) axis.add(new Option(key === 'off' ? 'Off' : key.toUpperCase() + ' plane', key));
  const position = element('input');
  position.type = 'range';
  position.step = 'any';
  position.setAttribute('aria-label', 'Section position');
  const flip = action('Flip side', () => {
    plane.keep = plane.keep === 'positive' ? 'negative' : 'positive';
    viewport.clip(plane);
  });
  let plane = null;
  const toggle = action('Clip', () => {
    popover.hidden = !popover.hidden;
    toggle.setAttribute('aria-expanded', !popover.hidden);
  }, 'clip');
  toggle.setAttribute('aria-expanded', 'false');
  popover.hidden = true;
  popover.append(axis, position, flip);
  stage.append(popover);
  stage.addEventListener('keydown', e => {
    if (e.key === 'Escape' && !popover.hidden) { toggle.click(); toggle.focus(); }
  });
  function set(value) {
    plane = value && {...value, origin: [...value.origin]};
    flip.disabled = position.disabled = !plane;
    toggle.setAttribute('aria-pressed', !!plane);
    if (plane) {
      const [lo, hi] = viewport.bounds();
      const dot = v => v.reduce((sum, x, i) => sum + x * plane.normal[i], 0);
      const project = (a, b) => dot(a.map((x, i) => plane.normal[i] < 0 ? b[i] : x));
      position.min = project(lo, hi);
      position.max = project(hi, lo);
      position.value = dot(plane.origin);
    } else axis.value = 'off';
    viewport.clip(plane);
  }
  axis.onchange = () => {
    const i = ['x', 'y', 'z'].indexOf(axis.value);
    if (i < 0) return set(null);
    const [lo, hi] = viewport.bounds();
    const origin = lo.map((x, j) => (x + hi[j]) / 2);
    set({origin, normal: lo.map((_, j) => Number(i === j)), keep: 'positive'});
  };
  position.oninput = () => {
    plane.origin = plane.normal.map(x => x * position.valueAsNumber);
    viewport.clip(plane);
  };
  set(null);
  return {toggle, set};
}

function mountReview(root, data) {
  document.title = data.title + ' — Smith';
  const header = element('header');
  const title = element('h1', '', data.title);
  title.title = data.title;
  const revision = element('span', 'revision');
  const views = element('nav');
  views.setAttribute('aria-label', 'Views');
  const stage = element('article');
  const canvas = element('canvas');
  canvas.setAttribute('aria-label', 'Model. Arrow keys orbit, Shift and arrows pan, plus and minus zoom.');
  const tools = element('div', 'tools');
  const notice = element('p', 'notice');
  notice.setAttribute('role', 'status');
  notice.hidden = true;
  const hint = element('footer', '', matchMedia('(pointer: coarse)').matches ?
    'Drag to orbit · Pinch to zoom · Two fingers to pan' : 'Drag to orbit · Shift + drag to pan · Scroll to zoom');
  header.append(title, revision, views);
  stage.append(canvas, tools, notice, hint);
  root.replaceChildren(header, stage);
  const viewport = createViewport(canvas, data.meshes, {
    onOrbit: () => { for (const button of views.children) button.setAttribute('aria-pressed', 'false'); }
  });
  if (!viewport) {
    notice.hidden = false;
    notice.textContent = 'WebGL is unavailable. Enable hardware acceleration or open this file in another browser.';
    hint.remove();
    return;
  }
  canvas.addEventListener('webglcontextlost', () => {
    notice.textContent = 'Graphics interrupted. Waiting for the browser to restore the model…';
    notice.hidden = false;
  });
  canvas.addEventListener('webglcontextrestored', () => { notice.hidden = true; });
  const clip = clipping(stage, viewport);
  let edgesOn = data.edges;
  const edges = action('Edges', () => {
    edgesOn = !edgesOn;
    viewport.edges(edgesOn);
    edges.setAttribute('aria-pressed', edgesOn);
  }, 'edges');
  edges.setAttribute('aria-pressed', edgesOn);
  viewport.edges(edgesOn);
  const full = action('Fullscreen', async () => {
    if (document.fullscreenElement) await document.exitFullscreen();
    else await root.requestFullscreen();
  }, 'fullscreen');
  full.hidden = !document.fullscreenEnabled;
  document.addEventListener('fullscreenchange', () => {
    full.title = document.fullscreenElement ? 'Exit fullscreen' : 'Fullscreen';
    full.setAttribute('aria-label', full.title);
  });
  const save = action('Save PNG', () => {
    viewport.draw();
    canvas.toBlob(blob => {
      if (!blob) return;
      const a = element('a');
      a.href = URL.createObjectURL(blob);
      a.download = `Smith-${revision.textContent.slice(-8)}.png`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    });
  }, 'download');
  tools.append(action('Fit model', () => viewport.fit(), 'reset'), edges, clip.toggle, save, full);

  function load(scene) {
    revision.textContent = 'Rev ' + scene.revision.slice(0, 8);
    revision.title = scene.revision;
    viewport.setItems(scene.items.filter(item => item.installed || item.kind === 'reference'));
    const buttons = data.views.map(name => action(human(name), () => {
      viewport.view(name);
      for (const [i, button] of buttons.entries()) button.setAttribute('aria-pressed', data.views[i] === name);
    }));
    views.replaceChildren(...buttons);
    buttons[0].click();
  }
  load(data.variants[0]);
}
