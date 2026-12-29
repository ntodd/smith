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

  function action(parent, label, mesh, color, valid, jump) {
    const button = add(parent, "button", label);
    button.type = "button";
    const choice = { button, mesh, color, valid };
    if (mesh) button.setAttribute("aria-pressed", "false");
    button.addEventListener("click", () => {
      const toggleOff = active === choice;
      if (jump && !toggleOff) jump();
      active = mesh && !toggleOff ? choice : null;
      update();
    });
  }

  function overlay(parent, label, mesh, color) {
    if (mesh) action(parent, `Show ${label}`, mesh, color, base);
  }

  function update() {
    for (const refresh of updates) refresh();
    if (active && !active.valid()) active = null;
    if (shown === active) return;
    shown?.button.setAttribute("aria-pressed", "false");
    shown = active;
    shown?.button.setAttribute("aria-pressed", "true");
    api.setOverlays(shown ? [{ key: `:evidence:${shown.mesh}`, mesh: shown.mesh, matrix: identity, color: shown.color }] : []);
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
    const pass = firstContact ? "Contact observed in range" : continuous ? "Travel verified" : "No violations at samples";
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
        action(jumps, label, e.mesh, red, () => valid() && current() === e.value, () => api.setPose(slider, e.value));
        const info = add(jumps, "div", note, "ev-meta");
        updates.push(() => { info.hidden = body.hidden; });
      } else {
        field(body, label, note);
      }
      if (e.bracket) field(details, `${labels[e.kind]} bracket`, e.bracket.map(n => q(position(n))).join(" to "));
    }
  }

  function check(parent, c) {
    const value = v => Array.isArray(v) ? v.map(p => p.map(num).join(", ")).join(" to ") + " mm" : quantity(v, c.unit);
    const title = words(c.topology || c.kind || `Check ${c.index}`);
    add(parent, "div", [title, ...(c.models || [])].join(" · "), "ev-meta");
    if (c.analysis) return travel(parent, c);
    const body = guarded(parent, base, "Restore the installed pose.");
    outcome(body, c, c.sampling ? "Samples passed" : "Passed");
    if (c.measurement_status === "failed") {
      add(body, "strong", `${c.region || "Measured region"} · Failed`, "ev-failed");
    } else if (c.region) field(body, "Region", c.region);
    for (const error of c.errors || []) {
      const region = error.region ? `${error.region} · ` : "";
      add(body, "div", `${region}solid ${error.solid_index + 1}: ${words(error.reason)}`, "ev-warning");
    }
    if (c.measured != null) field(body, c.sampling ? "Worst sample" : "Measured", value(c.measured));
    if (c.expected != null) field(body, "Target", value(c.expected));
    if (c.tolerance != null) field(body, "Tolerance", value(c.tolerance));
    if (c.interference_mm3 != null) field(body, "Overlap", quantity(c.interference_mm3, "mm3"));
    if (c.volume_tolerance != null) field(body, "Overlap tolerance", quantity(c.volume_tolerance, "mm3"));
    if (c.sampling) add(body, "div", `${c.sampling.samples} samples · ${quantity(c.sampling.deflection_mm)} deflection`, "ev-meta");
    for (const p of [c.point, c.point_a, c.point_b]) if (p) field(body, "Point", `${p.map(num).join(", ")} mm`);
  }

  for (const report of scene.inspections) {
    const block = add(root, "div", null, "ev-report");
    add(block, "h3", report.name);
    if (report.kind === "travel") {
      travel(block, report);
    } else if (report.kind === "run") {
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
  return update;
}
