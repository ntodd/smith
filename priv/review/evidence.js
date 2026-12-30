export function mountEvidence(api) {
  const { scene, root, values } = api;
  root.classList.add("evidence");
  const updates = [];
  const labels = { first_contact: "First contact", first_violation: "First violation",
    first_interference: "First collision", minimum_clearance: "Closest pose",
    maximum_interference: "Peak overlap" };
  const units = { mm: " mm", degrees: "°", mm2: " mm²", mm3: " mm³", count: "" };
  const num = n => Number(n.toPrecision(8));
  const quantity = (n, unit = "mm") => n == null ? "Not measured" : `${num(n)}${units[unit]}`;
  const words = s => s.replaceAll("_", " ");
  const pose = c => Object.hasOwn(values, c.id) ? values[c.id] : c.value;
  const matches = id => api.layout() === "installed" && scene.controls.every(c => c.id === id || pose(c) === c.value);
  const base = () => matches(null);
  const inspected = () => base() && api.allVisible();
  const identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
  const red = [204, 53, 35], green = [23, 145, 102];
  let active = null, shown = null;

  function add(parent, tag, text, className) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    parent.append(node);
    return node;
  }

  function field(parent, label, value) {
    const row = add(parent, "div", null, "ev-field");
    add(row, "span", label);
    add(row, "span", value);
  }

  function action(parent, label, { mesh, color, witness, valid = base, jump }) {
    const button = add(parent, "button", label);
    button.type = "button";
    const choice = { button, mesh, color, witness, valid };
    if (mesh || witness) button.setAttribute("aria-pressed", "false");
    button.addEventListener("click", () => {
      const toggleOff = active === choice;
      if (jump && !toggleOff) jump();
      active = (mesh || witness) && !toggleOff ? choice : null;
      update();
    });
  }

  function overlay(parent, label, mesh, color) {
    if (mesh) action(parent, `Show ${label}`, { mesh, color });
  }

  function update() {
    for (const refresh of updates) refresh();
    if (active && !active.valid()) active = null;
    if (shown === active) return;
    const previous = shown;
    previous?.button.setAttribute("aria-pressed", "false");
    shown = active;
    shown?.button.setAttribute("aria-pressed", "true");
    if (previous?.witness || shown?.witness) api.setWitness(shown?.witness);
    if (previous?.mesh || shown?.mesh) {
      api.setOverlays(shown?.mesh ? [{ key: `:evidence:${shown.mesh}`, mesh: shown.mesh, matrix: identity, color: shown.color }] : []);
    }
  }

  function clearWitness() {
    if (!active?.witness) return;
    active = null;
    update();
  }

  function guarded(parent, valid, message) {
    const warning = add(parent, "div", null, "ev-warning");
    warning.setAttribute("role", "status");
    const body = add(parent, "div");
    updates.push(() => {
      body.hidden = !valid();
      const text = body.hidden ? `Not inspected. ${message}` : "";
      if (warning.textContent !== text) warning.textContent = text;
    });
    return body;
  }

  function outcome(parent, report, pass = "Passed") {
    const { status, reason } = report;
    const label = status === "error" ? "Inconclusive" : status === "failed" ? "Failed" : pass;
    add(parent, "strong", reason ? `${label}: ${words(reason)}` : label, `ev-${status}`);
  }

  function range(parent, path, current, valid) {
    const [a, b] = path.range;
    const spans = path.analysis.unresolved_intervals;
    const count = path.analysis.evaluations / path.obstacles.length;
    const fraction = t => `${100 * t / Math.abs(b - a)}%`;
    const track = add(parent, "div", null, "ev-track");
    track.setAttribute("aria-hidden", "true");
    track.dataset.coverage = path.analysis.coverage;
    if (path.analysis.coverage === "sampled") {
      if (count <= 40) {
        for (let i = 0; i < count; i++) {
          add(track, "span", null, "ev-sample").style.left = `${100 * i / (count - 1)}%`;
        }
      }
    }
    if (path.analysis.method === "adaptive" && spans.length && path.reason !== "evaluation_limit") {
      track.dataset.coverage = "partial";
    }
    for (const span of spans) {
      const band = add(track, "span", null, "ev-unresolved");
      band.style.left = fraction(span.from);
      band.style.width = fraction(span.to - span.from);
    }
    for (const e of path.events) {
      if (e.kind === "first_interference" || e.kind === "first_violation") {
        add(track, "span", null, "ev-event").style.left = fraction(e.at);
      }
    }
    if (current) {
      const marker = add(track, "span", null, "ev-current");
      const hint = add(parent, "div", null, "ev-warning");
      updates.push(() => {
        if (!valid()) return;
        const value = current();
        const progress = Math.abs(value - a);
        marker.style.left = fraction(progress);
        let text = "";
        if (path.analysis.coverage === "sampled") {
          const length = Math.abs(b - a);
          const i = Math.round(progress / length * (count - 1));
          const sample = a + Math.sign(b - a) * (length * i / (count - 1));
          if (value !== b && value !== sample) text = "Between samples. This pose was not checked.";
        } else if (spans.some(s => progress >= s.from && progress <= s.to)) {
          text = "This interval is unresolved.";
        }
        if (hint.textContent !== text) hint.textContent = text;
      });
    }
    field(parent, quantity(a, path.unit), quantity(b, path.unit));
  }

  function travel(parent, path) {
    const { analysis, events, unit, slider, range: [a, b] } = path;
    const control = scene.controls.find(c => c.id === slider);
    const current = path.joint && (() => control ? pose(control) : path.joint.initial);
    const inRange = value => value >= Math.min(a, b) && value <= Math.max(a, b);
    const valid = () => matches(slider) && (!current || inRange(current()));
    const q = n => quantity(n, unit);
    const position = n => n === Math.abs(b - a) ? b : a + Math.sign(b - a) * n;
    const firstContact = path.kind === "first_contact";
    const targets = path.obstacles.map(o => o.name).join(", ");
    const subject = path.joint ? `${path.joint.path} ${path.joint.coordinate}` : path.name || "Travel";
    add(parent, "div", `${subject} against ${targets}`, "ev-meta");
    const sampled = analysis.coverage === "sampled";
    const continuous = analysis.coverage === "continuous";
    if (analysis.method === "sampled") add(parent, "div", "Poses between samples are unverified.", "ev-meta");
    const body = guarded(parent, valid, path.joint && !control && !inRange(path.joint.initial)
      ? "The installed pose is outside the checked range."
      : "Restore the installed pose and checked range.");
    const blocked = path.kind === "blocked";
    const pass = blocked ? "Blocked" : firstContact ? "Contact observed in range" : continuous ? "Travel verified" : "No violations at samples";
    outcome(body, path, pass);
    add(body, "span", sampled ? "Sampled only" : continuous ? "Continuous" : "Inconclusive intervals", "ev-coverage");
    range(body, path, current, valid);
    const closest = events.find(e => e.kind === "minimum_clearance");
    if (closest) field(body, "Smallest observed gap", quantity(closest.measured));
    if (analysis.clearance_lower_bound != null) {
      // Never round a proved lower bound up, even by a fraction of a micron.
      const bound = analysis.clearance_lower_bound;
      const lower = Math.floor(bound * 1e8) / 1e8;
      field(body, "Gap lower bound", `${lower > 0 && lower <= bound ? lower : bound} mm`);
    }
    if (firstContact) field(body, "Contact target (progress)", `${q(path.expected)} ± ${q(path.tolerance)}`);
    else if (blocked) field(body, "Required", "Material in the way");
    else field(body, "Required gap", `≥ ${quantity(path.minimum)}`);
    const details = add(body, "details");
    add(details, "summary", `${analysis.evaluations} evaluations · ${words(analysis.method)}`);
    field(details, "Resolution", q(analysis.resolution));
    if (!firstContact) field(details, "Gap tolerance", quantity(path.tolerance));
    if (path.compliant_travel != null) field(details, "Compliance limit (progress)", q(path.compliant_travel));
    if (path.unobstructed_travel != null) field(details, "Unobstructed progress", q(path.unobstructed_travel));
    if (path.motion.direction) field(details, "Direction", path.motion.direction.map(num).join(", "));
    if (path.motion.axis) {
      field(details, "Axis", path.motion.axis.map(num).join(", "));
      field(details, "Pivot", `${path.motion.origin.map(num).join(", ")} mm`);
      field(details, "Turn", q(path.motion.angle));
    }
    field(details, "Overlap tolerance", quantity(path.volume_tolerance, "mm3"));
    for (const s of analysis.unresolved_intervals) {
      field(details, `Unresolved · ${s.against}`, `${q(position(s.from))} to ${q(position(s.to))}`);
    }
    const jumps = events.some(e => e.jump) && add(parent, "div");
    if (jumps) {
      const instruction = "Choose an event to restore the inspected pose.";
      jumps.setAttribute("role", "group");
      jumps.setAttribute("aria-label", instruction);
      add(jumps, "div", instruction, "ev-meta");
      updates.push(() => { jumps.hidden = api.layout() !== "installed"; });
    }
    for (const e of events) {
      const label = `${labels[e.kind]} · ${q(e.value)}`;
      const measurement = e.interference_mm3 > 0 ? `${quantity(e.interference_mm3, "mm3")} overlap` : `${quantity(e.measured)} gap`;
      const note = `${e.against} · ${measurement}`;
      if (e.jump) {
        action(jumps, label, { mesh: e.mesh, color: red, valid: () => valid() && current() === e.value,
          jump: () => api.setPose(slider, e.value) });
        const info = add(jumps, "div", note, "ev-meta");
        updates.push(() => { info.hidden = body.hidden; });
      } else {
        field(body, label, note);
      }
      if (e.bracket) field(details, `${labels[e.kind]} bracket`, e.bracket.map(n => q(position(n))).join(" to "));
    }
  }

  const coords = p => `${p.map(num).join(", ")} mm`;

  function scope(parent, c) {
    if (c.scope) field(parent, c.scope.mode === "only" ? "Only" : "Except", c.scope.names.join(", "));
    if (c.feature) field(parent, "Feature", c.feature);
    if (c.mode) field(parent, "Probe", words(c.mode));
    if (c.within) field(parent, "Within", c.within.map(coords).join(" to "));
  }

  function coverage(parent, c) {
    const stats = c.sampling;
    if (!stats && !c.coverage) return;
    const partial = c.coverage === "inconclusive" || c.errors?.length || c.status === "error";
    const parts = [partial ? "Incomplete coverage" : "Sampled only"];
    if (stats?.samples != null) parts.push(`${stats.samples} samples`);
    const resolution = stats?.resolution_mm ?? stats?.resolution;
    if (resolution != null) parts.push(`${quantity(resolution)} resolution`);
    if (stats?.deflection_mm != null) parts.push(`${quantity(stats.deflection_mm)} deflection`);
    if (stats?.excluded_samples) parts.push(`${stats.excluded_samples} excluded`);
    add(parent, "div", parts.join(" · "), "ev-meta");
  }

  function measurement(parent, title, label, dimension, a, b, failed) {
    if (a && failed) {
      if (label) add(parent, "div", label, "ev-meta");
      action(parent, `Section · ${title} · ${dimension}`, { witness: { a, b, dimension }, valid: inspected });
    } else {
      field(parent, label || title, dimension);
    }
    if (a) {
      const details = add(parent, "details");
      add(details, "summary", b ? "Endpoints" : "Location");
      field(details, b ? "Start" : "Point", coords(a));
      if (b) field(details, "End", coords(b));
    }
  }

  function findings(parent, c) {
    const list = c.findings;
    const title = f => words(f.classification);
    const layer = f => f.layer == null ? "" : ` · Layer ${f.layer}`;
    let index = list.findIndex(f => f.status === "failed");
    if (index < 0) index = Math.max(0, list.findIndex(f => f.status === "error"));
    if (list.length > 1) {
      const picker = add(parent, "select");
      picker.setAttribute("aria-label", `Finding · ${words(c.kind)}`);
      list.forEach((f, i) => picker.add(new Option(`${i + 1}. ${title(f)}${layer(f)} · ${f.status}`, i)));
      picker.selectedIndex = index;
      picker.onchange = () => {
        if (active && detail.contains(active.button)) clearWitness();
        detail.replaceChildren();
        show(list[picker.selectedIndex]);
      };
    }
    const detail = add(parent, "div");
    show(list[index]);
    function show(f) {
      add(detail, "div", `${title(f)}${layer(f)}`, "ev-meta");
      if (list.length > 1 || f.status !== c.status || f.reason) outcome(detail, f, "Samples passed");
      scope(detail, f);
      const angle = f.angle != null;
      const span = !angle && f.span_mm != null;
      const dimension = angle ? quantity(f.angle, "degrees") : span ? quantity(f.span_mm) : quantity(f.area_mm2, "mm2");
      const pair = span && f.start && f.finish;
      measurement(detail, title(f), null, dimension, pair ? f.start : f.point, pair ? f.finish : null, f.status === "failed");
      if (span && f.maximum_span_mm != null) field(detail, "Maximum span", quantity(f.maximum_span_mm));
      if (angle && f.maximum_angle != null) field(detail, "Maximum angle", quantity(f.maximum_angle, "degrees"));
      if (f.supported_ends != null) field(detail, "Supported ends", `${f.supported_ends} of 2`);
      if (f.anchor_lengths_mm) field(detail, "Anchors", f.anchor_lengths_mm.map(n => quantity(n)).join(" / "));
    }
  }

  function check(parent, c) {
    const value = v => Array.isArray(v) ? v.map(p => p.map(num).join(", ")).join(" to ") + " mm" : quantity(v, c.unit);
    const title = words(c.topology || c.kind || `Check ${c.index}`);
    add(parent, "div", [title, ...(c.models || [])].join(" · "), "ev-meta");
    if (c.analysis) return travel(parent, c);
    const body = guarded(parent, inspected, "Restore the installed pose and show all components.");
    outcome(body, c, c.sampling || c.findings ? "Samples passed" : "Passed");
    scope(body, c);
    coverage(body, c);
    if (c.measurement_status === "failed") {
      add(body, "strong", `${c.region || "Measured region"} · Failed`, "ev-failed");
    } else if (c.region) field(body, "Region", c.region);
    for (const error of c.errors || []) {
      const where = [error.feature, error.region, error.solid_index == null ? null : `solid ${error.solid_index + 1}`].filter(Boolean);
      const prefix = where.length ? `${where.join(" · ")}: ` : "";
      add(body, "div", prefix + words(error.reason), "ev-warning");
    }
    if (c.findings?.length) findings(body, c);
    const showAggregate = c.findings?.length !== 1 || c.kind === 'unsupported_islands';
    if (showAggregate && c.measured != null) {
      const failed = c.status === "failed" || c.measurement_status === "failed";
      measurement(body, title, c.sampling ? "Worst sample" : "Measured", value(c.measured), c.point_a || c.point, c.point_b, failed);
    }
    if (showAggregate && c.expected != null && !(c.findings && c.measured == null)) {
      const target = ["wall_thickness", "feature_width", "floor_thickness", "thickness", "clearance"].includes(c.kind)
        ? "Minimum" : c.kind === "overhang" || c.kind === "overhangs" ? "Maximum" : "Target";
      field(body, target, value(c.expected));
    }
    if (c.tolerance != null) field(body, "Tolerance", value(c.tolerance));
    if (c.interference_mm3 != null) field(body, "Overlap", quantity(c.interference_mm3, "mm3"));
    if (c.volume_tolerance != null) field(body, "Overlap tolerance", quantity(c.volume_tolerance, "mm3"));
  }

  for (const report of scene.inspections) {
    const block = add(root, "div", null, "ev-report");
    add(block, "h3", report.name);
    if (report.kind === "travel" || report.kind === "blocked") {
      travel(block, report);
    } else if (report.kind === "run") {
      if (report.profile) {
        const { name, material, revision } = report.profile;
        const setup = add(block, "details");
        add(setup, "summary", `Profile · ${name} · ${material}`);
        field(setup, "Revision", revision);
        if (report.placement) {
          const { rotation, offset, on_bed } = report.placement;
          field(setup, "Print rotation", rotation ? `${quantity(rotation[1], "degrees")} about ${rotation[0].map(num).join(", ")}` : "None");
          field(setup, on_bed ? "Bed offset" : "Print offset", coords(offset));
        }
      }
      for (const c of report.checks) check(block, c);
      if (!report.checks.length) {
        const body = guarded(block, base, "Restore the installed pose.");
        for (const model of report.models) field(body, model.name, quantity(model.volume_mm3, "mm3"));
      }
    } else {
      const body = guarded(block, base, "Restore the installed pose.");
      if (report.kind === "compare") {
        add(body, "div", report.stage === "before" ? "Before changes" : "After changes", "ev-meta");
        field(body, "Added", quantity(report.added_mm3, "mm3"));
        field(body, "Removed", quantity(report.removed_mm3, "mm3"));
        overlay(body, "added material", report.added, green);
        overlay(body, "removed material", report.removed, red);
      } else {
        if (report.stage === "stock") add(body, "div", "Proposed pocket in uncut stock", "ev-meta");
        outcome(body, report, report.travel.every(t => t.analysis.coverage === "continuous") ? "Pocket verified" : "Sampled only");
        for (const problem of report.violations) add(body, "div", words(problem), "ev-failed");
        field(body, "Minimum floor", quantity(report.minimum_floor));
        field(body, "Minimum wall", quantity(report.minimum_wall));
        field(body, "Removed", quantity(report.removed_volume_mm3, "mm3"));
        for (const [name, loss] of Object.entries(report.protected)) field(body, `Loss · ${name}`, quantity(loss, "mm3"));
        overlay(body, "removed material", report.removed, red);
        for (const path of report.travel) travel(body, path);
      }
    }
  }
  return { update, clearWitness };
}
