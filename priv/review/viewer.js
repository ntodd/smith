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

function witnessPlane(eye, {a, b}) {
  let normal = eye;
  if (b) {
    const delta = b.map((v, i) => v - a[i]);
    const length = Math.hypot(...delta);
    if (length) {
      // Remove the component along the dimension to keep both ends in the cut.
      const unit = delta.map(v => v / length);
      const along = unit.reduce((sum, v, i) => sum + v * eye[i], 0);
      normal = eye.map((v, i) => v - along * unit[i]);
      if (Math.hypot(...normal) < 1e-6) {
        const [x, y, z] = unit;
        normal = Math.abs(x) > Math.abs(z) ? [-y, x, 0] : [0, -z, y];
      }
    }
  }
  const scale = Math.hypot(...normal);
  return {origin: a, normal: normal.map(v => v / scale), keep: 'negative'};
}

function clipping(stage, viewport, clearWitness) {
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
  let custom;
  function set(value, fromScene = false) {
    if (fromScene) {
      custom = value;
      if (axis.options.length > 4) axis.remove(4);
      if (custom) {
        axis.add(new Option('Scene plane', 'custom'));
        axis.value = 'custom';
      }
    }
    plane = value && {...value, origin: [...value.origin]};
    flip.disabled = position.disabled = !plane;
    toggle.setAttribute('aria-pressed', !!plane);
    if (!plane) axis.value = 'off';
    refresh();
    viewport.clip(plane);
  }
  function refresh() {
    if (plane) {
      const [lo, hi] = viewport.bounds();
      const dot = v => v.reduce((sum, x, i) => sum + x * plane.normal[i], 0);
      const project = (a, b) => dot(a.map((x, i) => plane.normal[i] < 0 ? b[i] : x));
      const value = dot(plane.origin);
      position.min = Math.min(value, project(lo, hi));
      position.max = Math.max(value, project(hi, lo));
      position.value = value;
    }
  }
  axis.onchange = () => {
    const selected = axis.value;
    clearWitness();
    axis.value = selected;
    if (axis.value === 'custom') return set(custom);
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
  const marker = element('div', 'ev-witness');
  marker.hidden = true;
  marker.setAttribute('aria-hidden', 'true');
  const span = element('span', 'ev-span');
  const dimension = element('span', 'ev-dimension');
  marker.append(span, dimension);
  stage.append(marker);
  const option = new Option('Measurement', 'witness');
  let witness, saved;
  function setWitness(next) {
    witness = next;
    if (!next) {
      marker.hidden = true;
      dimension.textContent = '';
      option.remove();
      axis.value = saved.axis;
      set(saved.plane);
      saved = null;
      return;
    }
    if (!saved) {
      saved = {axis: axis.value, plane};
      axis.add(option);
    }
    axis.value = 'witness';
    dimension.textContent = next.dimension;
    set(witnessPlane(viewport.towardsEye(), next));
    position.disabled = true;
    const outside = p => {
      const point = viewport.project(p, true);
      return !point || point[0] < 0 || point[1] < 0 || point[0] > stage.clientWidth || point[1] > stage.clientHeight;
    };
    if (outside(next.a) || (next.b && outside(next.b))) viewport.fit();
  }
  function project() {
    if (!witness) return;
    const a = viewport.project(witness.a, true);
    const b = witness.b ? viewport.project(witness.b, true) : a;
    marker.hidden = !a || !b;
    if (marker.hidden) return;
    const x = (a[0] + b[0]) / 2, y = (a[1] + b[1]) / 2;
    const dx = b[0] - a[0], dy = b[1] - a[1];
    span.style.width = `${Math.hypot(dx, dy)}px`;
    span.style.transform = `translate(${a[0]}px, ${a[1]}px) rotate(${Math.atan2(dy, dx)}rad)`;
    dimension.style.left = `${x}px`;
    dimension.style.top = `${y}px`;
    const left = x > stage.clientWidth / 2;
    dimension.classList.toggle('left', left);
    dimension.classList.toggle('below', y < 90 || (y < stage.clientHeight - 48 && (left ? dx * dy > 0 : dx * dy < 0)));
  }
  set(null);
  return {toggle, set, refresh, setWitness, project};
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
  const layouts = new Set(['installed', 'exploded', 'display']);
  let components, camera, showNotes, clip, evidence, player;
  function markViews(layout) {
    for (const [i, button] of Array.from(views.children).entries()) {
      const name = data.views[i];
      button.setAttribute('aria-pressed', layouts.has(name) ? name === layout : name === camera);
    }
  }
  let layout;
  const viewport = createViewport(canvas, data.meshes, {
    onPick: key => components?.select(key),
    onDraw: () => { showNotes?.(); clip?.project(); },
    onOrbit: () => { camera = null; markViews(layout); }
  });
  const showStills = mountStills(root, stage, views, revision, data, viewport);
  if (!viewport) return showStills(data.variants[0]);
  canvas.addEventListener('webglcontextlost', () => {
    clip?.project();
    notice.textContent = 'Graphics interrupted. Waiting for the browser to restore the model…';
    notice.hidden = false;
  });
  canvas.addEventListener('webglcontextrestored', () => { notice.hidden = true; });
  clip = clipping(stage, viewport, () => evidence?.clearWitness());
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
    tools.querySelector('.studio')?.remove();
    if (scene.stills[0].renderer === 'raytrace') {
      const studio = action('Studio', () => { player?.stop(); showStills(scene); });
      studio.className = 'studio';
      tools.prepend(studio);
    }
    revision.textContent = 'Rev ' + scene.revision.slice(0, 8);
    revision.title = scene.revision;
    showNotes = null;
    evidence?.clearWitness();
    evidence = null;
    player?.stop();
    player = null;
    clip.set(null, true);
    root.querySelector('aside')?.remove();
    const rail = element('aside');
    if (data.variants.length > 1) {
      const picker = element('select', 'variant');
      picker.setAttribute('aria-label', 'Design variant');
      data.variants.forEach((design, i) => picker.add(new Option(design.name, i, false, scene === design)));
      picker.onchange = () => {
        load(data.variants[picker.selectedIndex]);
        root.querySelector('.variant').focus();
      };
      section(rail, 'Design variant').append(picker);
    }
    const values = Object.create(null);
    const notes = mountNotes(stage, viewport, scene);
    const projected = new Map();
    if (notes) showNotes = () => notes(projected);
    const first = data.views[0];
    layout = layouts.has(first) ? first : 'installed';
    camera = layouts.has(first) ? 'isometric' : first;
    let rendered, overlays = [], allVisible;
    function draw(fit = false) {
      const visible = overlays.length
        ? rendered.map(item => ({...item, opacity: 0.18})).concat(overlays)
        : rendered;
      viewport.setItems(visible, fit);
      clip.refresh();
    }
    function update(fit = false) {
      const poses = poseMatrices(scene, values);
      const items = scene.items.map(item => {
        const pose = poses.get(item.key);
        const matrix = layout === 'installed' ? pose : pose.slice();
        if (layout !== 'installed') {
          for (let i = 0; i < 3; i++) {
            matrix[12+i] += item.display[i] + (layout === 'exploded' ? item.exploded[i] : 0);
          }
        }
        return {...item, matrix};
      });
      components?.paint(items, layout);
      if (notes) for (const item of items) projected.set(item.key, item);
      rendered = items;
      if (evidence) {
        allVisible = rendered.every(item => !item.enabled || !item.hidden);
        evidence.update();
      }
      player?.sync(layout === 'installed');
      draw(fit);
    }
    function restore(preset) {
      evidence?.clearWitness();
      setMotion(preset.pose);
      layout = preset.layout;
      components?.reset(preset.highlight);
      update(true);
      if (preset.view) {
        camera = preset.view;
        viewport.view(camera);
      }
      markViews(layout);
      clip.set(preset.clip, true);
    }
    if (scene.sequence) {
      player = mountSequence(rail, scene, values, {
        show: pose => {
          evidence?.clearWitness();
          setMotion(pose);
          const moved = layout !== 'installed';
          layout = 'installed';
          update(moved);
          if (moved) markViews(layout);
        },
        highlight: keys => { components?.reset(keys); update(); }
      });
    }
    if (scene.scenes.length) {
      const list = element('div', 'scenes');
      for (const preset of scene.scenes) list.append(action(preset.name, () => restore(preset)));
      section(rail, 'Scenes').append(list);
    }
    const setMotion = mountMotion(rail, scene, values, update);
    components = scene.assembly || scene.items.some(item => item.material) || scene.scenes.some(p => p.highlight.length)
      ? mountComponents(rail, scene, update) : null;
    if (scene.inspections.length) {
      const container = element('div');
      const inspection = section(rail, 'Inspection');
      inspection.querySelector('h2').append(action('Restore pose', () => restore({layout: 'installed'})));
      inspection.append(container);
      evidence = mountEvidence({
        scene, root: container, values,
        setWitness: clip.setWitness,
        allVisible: () => allVisible,
        layout: () => layout,
        setPose: (key, value) => restore({layout: 'installed', pose: {[key]: value}}),
        setOverlays: items => { overlays = items; draw(); }
      });
    }
    if (rail.childElementCount) root.append(rail);
    views.replaceChildren(...data.views.map(name => action(human(name), () => {
      if (layouts.has(name)) {
        layout = name;
        update(true);
      } else {
        camera = name;
        viewport.view(name);
      }
      markViews(layout);
    })));
    markViews(layout);
    update();
    viewport.view(camera);
  }
  load(data.variants[0]);
}
