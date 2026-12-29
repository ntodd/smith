import { drawing } from './drawing.js';
import { toolbar, iconButton } from './toolbar.js';
import { createViewport } from './viewport.js';

export function init(ctx, data) {
  if (data.svg) return drawing(ctx, data);
  const panel = document.createElement("div");
  panel.className = "smith-preview";
  const style = document.createElement("style");
  style.textContent = `
    .smith-preview { border:1px solid #d4dce5; border-radius:10px; overflow:hidden;
      font:14px system-ui; color:#243247; background:#f8fafc; }
    .smith-preview canvas { display:block;height:420px; }
    .smith-preview canvas:focus-visible { outline:2px solid #075985; outline-offset:-2px; }
    .smith-preview canvas[hidden] { display:none; }
    .smith-preview:fullscreen { display:flex; flex-direction:column; border:0; border-radius:0; }
    .smith-preview:fullscreen canvas { flex:1; min-height:0; height:0; }
  `;
  ctx.root.append(style);
  const {header: bar, controls} = toolbar(ctx, panel, data.label);
  const reset = iconButton("Reset view", "reset");
  const save = iconButton("Download PNG", "download");
  const fullscreen = iconButton("Fullscreen", "fullscreen");
  fullscreen.setAttribute("aria-pressed", "false");
  fullscreen.disabled = !document.fullscreenEnabled || typeof panel.requestFullscreen !== "function";
  fullscreen.title = fullscreen.disabled ? "Fullscreen is unavailable in this browser or notebook embed." : "Show the 3D preview fullscreen";
  for (const button of [reset, save, fullscreen]) button.type = "button";
  const views = document.createElement("select"); views.setAttribute("aria-label", "View");
  for (const name of ["isometric","top","bottom","front","back","right","left"]) {
    const option = document.createElement("option"); option.value=name; option.textContent=name[0].toUpperCase()+name.slice(1); views.append(option);
  }
  views.value=data.view || "isometric";
  const edges = iconButton("Edges", "edges");
  let showEdges=Boolean(data.edges); edges.setAttribute("aria-pressed",String(showEdges));
  const clipAxis=document.createElement("select"); clipAxis.setAttribute("aria-label","Clipping plane");
  for (const [value,text] of [["off","No clipping"],["x","Clip X"],["y","Clip Y"],["z","Clip Z"],...(data.clip?[["custom","Specified plane"]]:[])]) {
    const option=document.createElement("option");option.value=value;option.textContent=text;clipAxis.append(option);
  }
  const clipPosition=document.createElement("input");clipPosition.type="range";clipPosition.min="0";clipPosition.max="100";clipPosition.value="50";clipPosition.setAttribute("aria-label","Clip position");
  const clipSide=document.createElement("button");clipSide.textContent="Flip clip";clipSide.type="button";
  clipAxis.value=data.clip?"custom":"off";
  const clipping = iconButton("Clipping", "clip");
  const clipOptions = document.createElement("div");
  clipOptions.className = "smith-clip-options";
  clipOptions.id = `smith-clip-${crypto.randomUUID()}`;
  clipOptions.hidden = true;
  clipping.setAttribute("aria-controls", clipOptions.id);
  clipping.setAttribute("aria-expanded", "false");
  for (const [text, control] of [["Plane", clipAxis], ["Position", clipPosition]]) {
    const label = document.createElement("label"); label.append(text, control); clipOptions.append(label);
  }
  clipOptions.append(clipSide);
  function closeClipping() {
    clipOptions.hidden = true; clipping.setAttribute("aria-expanded", "false");
  }
  clipping.onclick = () => {
    clipOptions.hidden = !clipOptions.hidden;
    clipping.setAttribute("aria-expanded", String(!clipOptions.hidden));
    if (!clipOptions.hidden) clipAxis.focus();
  };
  panel.addEventListener("keydown", event => {
    if (event.key === "Escape" && !clipOptions.hidden) {
      event.preventDefault(); closeClipping(); clipping.focus();
    }
  });
  panel.addEventListener("pointerdown", event => {
    if (!clipOptions.contains(event.target) && !clipping.contains(event.target)) closeClipping();
  });
  panel.addEventListener("focusout", event => {
    if (!clipOptions.contains(event.relatedTarget) && !clipping.contains(event.relatedTarget)) closeClipping();
  });
  controls.append(views, edges, clipping, reset, save, fullscreen);
  const canvas = document.createElement("canvas");
  const meshes = data.meshes || {model: data};
  const items = data.items || [{
    key: "model", mesh: "model", color: [66, 168, 199],
    matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
  }];
  const keys = "Arrow keys rotate, Shift and arrows pan, plus and minus zoom, F fits the model.";
  canvas.setAttribute("aria-label", `${data.label}. ${keys}${data.items ? " Use [ and ] to select a part. Escape clears selection." : ""}`);
  canvas.style.cssText = "width:100%;cursor:grab";
  const caption = document.createElement("div");
  caption.style.cssText = "padding:8px 12px;background:#f8fafc;font-size:12px;flex-shrink:0;overflow-wrap:anywhere";
  caption.setAttribute("role", "status");
  let triangles = 0, curves = 0;
  for (const item of items) {
    if (item.hidden) continue;
    const mesh = meshes[item.mesh];
    triangles += mesh.triangles.length;
    curves += mesh.lines?.length || 0;
  }
  const geometry = triangles ? `${triangles.toLocaleString()} triangles` : `${curves} curves`;
  const summary = `${geometry} · ${data.revision.slice(0, 12)} · Drag to rotate · Shift-drag to pan · Scroll to zoom`;
  let selection = null;
  function describe() {
    const hint = selection === null ? "Click a part to select" : `Selected: ${selection}`;
    caption.textContent = data.items ? `${summary} · ${hint}` : summary;
  }
  describe();
  const status = document.createElement("div"); status.setAttribute("role", "status"); status.hidden = true;
  status.style.cssText = "padding:8px 12px;flex-shrink:0";
  panel.append(bar, clipOptions, canvas, caption, status); ctx.root.append(panel);
  fullscreen.onclick = async () => {
    status.hidden = true;
    try {
      if (document.fullscreenElement === panel) await document.exitFullscreen();
      else await panel.requestFullscreen();
    } catch {
      status.textContent = "Fullscreen could not be changed. Check your browser or notebook permissions.";
      status.hidden = false;
    }
  };
  panel.addEventListener("fullscreenchange", () => {
    const active = document.fullscreenElement === panel;
    fullscreen.setAttribute("aria-label", active ? "Exit fullscreen" : "Fullscreen");
    fullscreen.setAttribute("aria-pressed", String(active));
    fullscreen.title = active ? "Exit fullscreen (Esc)" : "Show the 3D preview fullscreen";
  });
  const viewport = createViewport(canvas, meshes, {
    onPick: data.items ? key => {
      if (key === selection) return;
      selection = key;
      viewport.setItems(items.map(item => item.key === key ? {...item, selected: true} : item));
      describe();
    } : undefined
  });
  function unavailable(message) {
    closeClipping();
    for (const button of [views, edges, clipping, reset, save]) button.disabled = true;
    caption.textContent = message;
  }
  if (!viewport) {
    canvas.hidden = true;
    unavailable("WebGL is unavailable in this browser. Enable hardware acceleration or use a browser with WebGL support.");
    return;
  }
  canvas.addEventListener("webglcontextlost", () => {
    unavailable("The browser paused 3D graphics. Waiting for WebGL to recover. Reload the preview if it stays blank.");
  });
  canvas.addEventListener("webglcontextrestored", () => {
    for (const button of [views, edges, clipping, reset, save]) button.disabled = false;
    describe();
  });

  let keep = data.clip?.keep || "positive";
  function updateClip() {
    const axis = clipAxis.value;
    clipPosition.disabled = axis === "off" || axis === "custom";
    clipSide.disabled = axis === "off";
    clipping.setAttribute("aria-pressed", String(axis !== "off"));
    if (axis === "off") return viewport.clip(null);
    if (axis === "custom") return viewport.clip({...data.clip, keep});
    const [min, max] = viewport.bounds();
    const i = "xyz".indexOf(axis);
    const origin = [0, 0, 0], normal = [0, 0, 0];
    origin[i] = min[i] + (max[i] - min[i]) * Number(clipPosition.value) / 100;
    normal[i] = 1;
    viewport.clip({origin, normal, keep});
  }
  views.onchange = () => viewport.view(views.value);
  edges.onclick = () => {
    showEdges = !showEdges;
    edges.setAttribute("aria-pressed", String(showEdges));
    viewport.edges(showEdges);
  };
  clipAxis.onchange = clipPosition.oninput = updateClip;
  clipSide.onclick = () => {
    keep = keep === "negative" ? "positive" : "negative";
    updateClip();
  };
  reset.onclick = () => {
    views.value = data.view || "isometric";
    viewport.view(views.value);
  };
  save.onclick = () => {
    viewport.draw();
    canvas.toBlob(blob => {
      if (!blob) {
        status.textContent = "Could not create the PNG. Try again after the preview has finished drawing.";
        status.hidden = false;
        return;
      }
      const url = URL.createObjectURL(blob);
      const link = document.createElement("a");
      link.href = url;
      link.download = `smith-${data.revision.slice(0, 12)}.png`;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    }, "image/png");
  };
  viewport.view(views.value);
  viewport.edges(showEdges);
  updateClip();
  viewport.setItems(items, true);
}
