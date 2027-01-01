function mountComponents(rail, scene, changed) {
  const panel = section(rail, 'Components');
  const hidden = new Set(), ghost = new Set(), rows = new Map();
  let selected = new Set(), layout = 'installed';
  const enabled = item => layout !== 'installed' || item.enabled;

  const all = action('Show all', () => { reset(); changed(true); });
  panel.querySelector('h2').append(all);
  const groups = new Map();
  function parent(path) {
    if (!path.length) return panel;
    const key = path.join('/');
    if (!groups.has(key)) {
      const group = element('details');
      group.open = true;
      group.append(element('summary', '', human(path.at(-1))));
      parent(path.slice(0, -1)).append(group);
      groups.set(key, group);
    }
    return groups.get(key);
  }
  function select(key) {
    selected = rows.has(key) ? new Set([key]) : new Set();
    if (selected.size) {
      const row = rows.get(key);
      for (let p = row.button.parentElement; p !== panel; p = p.parentElement) {
        if (p.tagName === 'DETAILS') p.open = true;
      }
    }
    changed();
  }
  function swatch(color) {
    const node = element('span', 'swatch');
    node.style.backgroundColor = `rgb(${color.join(',')})`;
    return node;
  }
  for (const item of scene.items) {
    const path = item.material ? [item.key] : item.key.split('/');
    const name = path.pop();
    const row = element('div', 'component');
    const checkbox = element('input');
    checkbox.type = 'checkbox';
    checkbox.setAttribute('aria-label', 'Show ' + item.key);
    checkbox.onchange = () => {
      if (checkbox.checked) hidden.delete(item.key);
      else { hidden.add(item.key); selected.delete(item.key); }
      changed();
    };
    const button = action('', () => select(item.key));
    const label = item.material ? item.key : human(name);
    // The colors of a material part are in the list below it.
    if (!item.regions) button.append(swatch(item.color));
    button.append(element('span', 'part-name', label));
    const detail = item.material || (item.kind === 'reference' ? 'Reference' : !item.installed ? 'Extra' : '');
    if (detail) button.append(element('small', '', detail));
    button.title = item.key;
    row.append(checkbox, button);
    parent(path).append(row);
    if (item.regions) {
      const list = element('ul', 'regions');
      list.setAttribute('aria-label', 'Materials of ' + item.key);
      for (const {name, material, color} of item.regions) {
        const region = element('li');
        region.append(swatch(color), element('span', '', name), element('small', '', material));
        list.append(region);
      }
      parent(path).append(list);
    }
    rows.set(item.key, {item, checkbox, button});
  }

  const tools = element('div', 'part-actions');
  const hide = action('Hide', () => {
    for (const key of selected) hidden.add(key);
    selected.clear();
    changed();
  });
  const isolate = action('Isolate', () => {
    for (const key of rows.keys()) {
      if (selected.has(key)) hidden.delete(key); else hidden.add(key);
    }
    changed(true);
  });
  const translucent = action('Translucent', () => {
    const clear = [...selected].every(key => ghost.has(key));
    for (const key of selected) { if (clear) ghost.delete(key); else ghost.add(key); }
    changed();
  });
  tools.append(hide, isolate, translucent);
  panel.append(tools);

  function reset(highlight = []) {
    selected = new Set(highlight);
    hidden.clear();
    ghost.clear();
  }
  function paint(items, nextLayout) {
    layout = nextLayout;
    for (const item of items) {
      const {key} = item;
      const {checkbox, button} = rows.get(key);
      if (!enabled(item)) selected.delete(key);
      item.hidden = !enabled(item) || hidden.has(key);
      item.selected = selected.has(key);
      item.opacity = ghost.has(key) ? 0.28 : item.kind === 'reference' ? 0.55 : 1;
      checkbox.disabled = !enabled(item);
      checkbox.checked = !item.hidden;
      button.disabled = !!item.hidden;
      button.setAttribute('aria-pressed', item.selected);
    }
    for (const tool of tools.children) tool.disabled = !selected.size;
    translucent.setAttribute('aria-pressed', selected.size > 0 && [...selected].every(key => ghost.has(key)));
    all.disabled = !hidden.size && !ghost.size && !selected.size;
  }
  return {paint, select, reset};
}
