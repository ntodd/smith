function mountSequence(rail, scene, values, {show, highlight}) {
  const {phases, status, coverage, resolution, ignored} = scene.sequence;
  const end = phases.length;
  // Time counts phases: 1.25 is a quarter of the way through the second.
  const events = scene.sequence.events
    .map(event => ({...event, time: event.phase + event.progress}))
    .sort((a, b) => a.time - b.time);
  const problems = events.filter(event => event.kind !== 'minimum_clearance');
  let time = 0, current = null, playing = null;

  // The end of a phase belongs to it, not to the start of the next.
  function moment(at) {
    if (current?.time === at) return {index: current.phase, part: current.progress};
    const index = Math.max(0, Math.ceil(at) - 1);
    return {index, part: at - index};
  }
  function pose(at) {
    const {index, part} = moment(at), {from, to} = phases[index];
    return part === 1 ? to : Object.fromEntries(
      Object.entries(from).map(([id, value]) => [id, value + (to[id] - value) * part]));
  }
  const expected = (pose, {id, value}) => Object.hasOwn(pose, id) ? pose[id] : value;
  const matches = pose => scene.controls.every(control => values[control.id] === expected(pose, control));

  // Joints set one by one can still land on the path. Allow for rounding only.
  function locate() {
    for (const [i, {from, to}] of phases.entries()) {
      const id = Object.keys(from).find(id => from[id] !== to[id]);
      if (!id) continue;
      const part = (values[id] - from[id]) / (to[id] - from[id]);
      if (part < 0 || part > 1) continue;
      const on = pose(i + part);
      const close = control => {
        const goal = expected(on, control), {id} = control;
        return values[id] === goal || (from[id] !== to[id] && Math.abs(values[id] - goal) <= 1e-9);
      };
      if (scene.controls.every(close)) return i + part;
    }
  }

  const panel = section(rail, 'Sequence');
  panel.classList.add('sequence');
  const play = action('Play', () => playing ? stop() : start());
  panel.querySelector('h2').append(play);
  const verdict = element('p', 'seq-verdict');
  verdict.append(
    element('strong', `seq-${status}`, {passed: 'Passed', failed: 'Failed', error: 'Undecided'}[status]),
    ' · ' + {
      continuous: 'Whole path checked',
      sampled: `Touching parts checked every ${resolution} mm or less`,
      inconclusive: 'Part of the path is undecided',
      none: 'Nothing was checked'
    }[coverage]);
  panel.append(verdict);
  if (ignored.length) panel.append(element('p', 'seq-note', `Not checked: ${ignored.join(', ')}`));

  const row = element('div', 'slider');
  const input = element('input');
  input.type = 'range';
  input.min = 0;
  input.max = end;
  input.step = 'any';
  input.setAttribute('aria-label', 'Sequence');
  input.oninput = () => { stop(); current = null; go(input.valueAsNumber); };
  const output = element('div', 'seq-now');
  const marks = element('div', 'seq-marks');
  marks.setAttribute('aria-hidden', 'true');
  for (let i = 1; i < end; i++) marks.append(mark('', i));
  for (const {time} of problems) marks.append(mark('seq-problem', time));
  row.append(output, input, marks);
  panel.append(row);

  const steps = phases.map((phase, i) => {
    const button = action(`${i + 1}. ${phase.name}`, () => { stop(); current = null; go(i + 1); });
    button.className = `seq-${phase.status}`;
    return button;
  });
  const jumps = events.map(event => {
    const button = action(`${event.name} · ${percent(event.progress)} into phase ${event.phase + 1}`, () => {
      stop();
      reach(event);
    });
    button.className = `seq-${event.status}`;
    return button;
  });
  for (const buttons of [steps, jumps]) {
    const list = element('div', 'scenes');
    list.append(...buttons);
    if (buttons.length) panel.append(list);
  }

  function mark(cls, at) {
    const node = element('span', cls);
    node.style.left = `${100 * at / end}%`;
    return node;
  }
  function percent(part) {
    const n = part * 100;
    return `${Number(n.toFixed(n < 1 || n > 99 ? 1 : 0))}%`;
  }

  function go(at) {
    time = at;
    show(pose(at));
  }
  function reach(event) {
    current = event;
    go(event.time);
    highlight(event.highlight);
  }

  // Joints, scenes and layouts can leave the checked path. Claim nothing then.
  function sync(installed) {
    const known = [time, ...phases.keys(), end];
    const found = installed ? known.find(at => matches(pose(at))) ?? locate() : undefined;
    if (found !== time) stop();
    if (found === undefined) {
      current = null;
      label('Not a pose of this sequence');
    } else {
      if (found !== time) current = null;
      time = found;
      input.value = time;
      const {index, part} = moment(time), name = `${index + 1}. ${phases[index].name}`;
      label(`${name} · ${percent(part)}`, `${name}, ${percent(part)}`);
    }
    const ended = found === undefined ? {} : moment(found);
    steps.forEach((button, i) =>
      button.setAttribute('aria-pressed', ended.index === i && ended.part === 1));
    jumps.forEach((button, i) => button.setAttribute('aria-pressed', !!current && events[i] === current));
  }
  function label(text, spoken = text) {
    output.textContent = text;
    input.setAttribute('aria-valuetext', spoken);
  }

  function stop() {
    if (!playing) return;
    cancelAnimationFrame(playing.frame);
    clearTimeout(playing.timer);
    playing = null;
    play.textContent = 'Play';
  }
  function start() {
    // Two problems can share a moment; pause once at each.
    let seen = problems.indexOf(current);
    const more = current && problems.some((event, i) => event.time === time && i > seen);
    if (time >= end && !more) { current = null; time = 0; seen = -1; }
    playing = {};
    play.textContent = 'Pause';
    const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
    let last = performance.now();

    function advance(next) {
      const hit = problems.find((event, i) =>
        event.time <= next && (event.time > time || (event.time === time && i > seen)));
      if (hit) { stop(); return reach(hit); }
      if (next <= time) return schedule();
      current = null;
      seen = -1;
      go(next);
      if (next >= end) stop(); else if (playing) schedule();
    }
    function schedule() {
      if (still) playing.timer = setTimeout(() =>
        document.hidden ? schedule() : advance(Math.min(end, Math.floor(time) + 1)), 1000);
      else playing.frame = requestAnimationFrame(now => {
        // A hidden tab gets no frames. Do not make up for them in one step.
        const next = Math.min(end, time + Math.min(100, Math.max(0, now - last)) / 2500);
        last = now;
        advance(next);
      });
    }
    go(time);
    if (playing) schedule();
  }

  return {sync, stop};
}
