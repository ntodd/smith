function mountMotion(rail, scene, values, changed) {
  const sliders = [];
  function set(pose = {}) {
    for (const {input, output, control} of sliders) {
      const {id, value, unit} = control;
      const current = !input.disabled && Object.hasOwn(pose, id) ? pose[id] : value;
      values[id] = current;
      input.value = current;
      const text = number => `${number}${unit === '°' ? '' : ' '}${unit}`;
      input.setAttribute('aria-valuetext', text(current));
      // Playback passes through long decimals that would not fit the row.
      const short = Math.abs(current) < 0.001 ? current.toPrecision(3) : current.toFixed(3);
      output.textContent = text(Number(short));
      output.title = text(current);
    }
  }
  if (scene.controls.length) {
    const motion = section(rail, 'Motion');
    motion.querySelector('h2').append(action('Reset motion', () => { set(); changed(); }));
    for (const control of scene.controls) {
      const row = element('div', 'slider');
      const input = element('input');
      input.type = 'range';
      input.min = control.min;
      input.max = control.max;
      input.disabled = control.min === control.max;
      // Native step snapping would move off-grid inspection poses and hide the last endpoint.
      input.step = 'any';
      input.setAttribute('aria-label', control.label);
      const output = element('output');
      const bounds = element('div', 'ends');
      bounds.append(element('span', '', String(control.min)), element('span', '', String(control.max)));
      row.append(element('span', '', control.label), output, input, bounds);
      motion.append(row);
      sliders.push({control, input, output});
      const {min, max, step, id} = control;
      function grid(index) {
        if (index <= 0) return min;
        const point = min + index * step;
        const roundoff = Number.EPSILON * (Math.abs(min) + Math.abs(index * step));
        if (point >= max - roundoff) return max;
        if (Math.abs(point - control.value) <= roundoff) return control.value;
        if (Math.abs(point) <= roundoff) return 0;
        return Number(point.toPrecision(14));
      }
      function change(value) {
        values[id] = Math.max(min, Math.min(max, value));
        set(values);
        changed();
      }
      input.oninput = () => {
        const raw = input.valueAsNumber;
        change(typeof step === 'number' && raw > min && raw < max
          ? grid(Math.round((raw - min) / step)) : raw);
      };
      input.onkeydown = e => {
        if (e.key === 'Home' || e.key === 'End') {
          e.preventDefault();
          change(e.key === 'Home' ? min : max);
          return;
        }
        const sign = {ArrowRight: 1, ArrowUp: 1, ArrowLeft: -1, ArrowDown: -1}[e.key];
        if (sign && typeof step === 'number') {
          e.preventDefault();
          // A preset or endpoint may lie between steps. Take the nearest
          // point only if it is strictly ahead in the requested direction.
          const current = values[id];
          const index = Math.round((current - min) / step);
          const nearest = grid(index);
          change((nearest - current) * sign > 0 ? nearest : grid(index + sign));
        }
      };
    }
  }
  set();
  return set;
}

function mountNotes(stage, viewport, scene) {
  const layer = element('div', 'annotations');
  stage.querySelector('.annotations')?.remove();
  if (!scene.annotations.length) return null;
  stage.append(layer);
  const notes = scene.annotations.map(({at, on, text}) => {
    const node = element('span', 'annotation', text);
    layer.append(node);
    return {at, on, node};
  });
  return items => {
    for (const {at, on, node} of notes) {
      const item = on == null ? null : items.get(on);
      const [x, y, z] = at, m = item?.matrix;
      const world = m ? at.map((_, i) => x*m[i] + y*m[i+4] + z*m[i+8] + m[i+12]) : at;
      const p = item?.hidden ? null : viewport.project(world);
      node.hidden = !p;
      if (p) {
        node.style.left = p[0] + 'px';
        node.style.top = p[1] + 'px';
        node.classList.toggle('left', p[0] > stage.clientWidth / 2);
        node.classList.toggle('below', p[1] < 90);
      }
    }
  };
}
