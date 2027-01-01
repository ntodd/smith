// Offline reviews inline this module in a single file, so imports cannot resolve.
export function createViewport(canvas, meshes, options = {}) {
  const gl = canvas.getContext('webgl', {antialias: true, preserveDrawingBuffer: true});
  if (!gl) return null;

  const presets = {
    isometric: [Math.PI / 4, Math.atan(1 / Math.sqrt(2))],
    top: [0, Math.PI / 2], bottom: [0, -Math.PI / 2], front: [0, 0],
    back: [Math.PI, 0], right: [Math.PI / 2, 0], left: [-Math.PI / 2, 0]
  };
  let [yaw, pitch] = presets.isometric;
  // The share of the limiting canvas axis that a fitted model fills.
  const coverage = 0.85;
  let center = [0, 0, 0], extent = [1, 1], radius = 1, unfitted = true;
  let zoom = 1, panX = 0, panY = 0;
  let width, height, fitted, pixels, depth;
  const camera = new Float32Array(9);
  let showEdges = false, plane = null, boundsCache;
  const visible = [], opaque = [], transparent = [];
  const geometry = new Map();
  const model = new Float32Array(16);
  let program, uniforms, attributes, pickTarget, lost = false, destroyed = false;

  function initialize() {
    program = gl.createProgram();
    function shader(type, source) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(shader));
      gl.attachShader(program, shader);
      gl.deleteShader(shader);
    }
    shader(gl.VERTEX_SHADER, `
      attribute vec3 position, normal, color;
      uniform mat4 model;
      uniform mat3 camera;
      uniform vec3 scale;
      uniform vec2 pan;
      uniform vec4 clipPlane;
      varying mediump vec3 surfaceNormal, surfaceColor;
      varying mediump float distanceToPlane;
      void main() {
        vec3 world = (model * vec4(position, 1.0)).xyz;
        gl_Position = vec4((camera * world) * scale + vec3(pan, 0.0), 1.0);
        surfaceNormal = camera * mat3(model) * normal;
        surfaceColor = color;
        distanceToPlane = dot(world, clipPlane.xyz) - clipPlane.w;
      }
    `);
    shader(gl.FRAGMENT_SHADER, `
      precision mediump float;
      varying vec3 surfaceNormal, surfaceColor;
      varying float distanceToPlane;
      uniform bool picking, lines, selected;
      uniform vec3 pickColor;
      uniform float opacity;
      void main() {
        if (distanceToPlane < 0.0) discard;
        if (picking) { gl_FragColor = vec4(pickColor, 1.0); return; }
        vec3 n = gl_FrontFacing ? surfaceNormal : -surfaceNormal;
        float light = 0.35 + 0.65 * max(dot(n, normalize(vec3(-0.4, 0.7, 1.0))), 0.0);
        vec3 base = selected ? mix(surfaceColor, vec3(1.0, 0.62, 0.12), 0.8) : surfaceColor;
        vec3 ink = selected ? vec3(0.57, 0.23, 0.02) : vec3(0.1, 0.3, 0.4);
        gl_FragColor = vec4(lines ? ink : base * light, opacity);
      }
    `);
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program));
    gl.useProgram(program);
    const names = ['model', 'camera', 'scale', 'pan', 'clipPlane', 'lines', 'selected', 'opacity', 'picking', 'pickColor'];
    uniforms = Object.fromEntries(names.map(name => [name, gl.getUniformLocation(program, name)]));
    attributes = ['position', 'normal', 'color'].map(name => gl.getAttribLocation(program, name));
    gl.enableVertexAttribArray(attributes[0]);
    gl.enableVertexAttribArray(attributes[1]);
    gl.enable(gl.DEPTH_TEST);
    gl.enable(gl.POLYGON_OFFSET_FILL);
    gl.polygonOffset(1, 1);
    gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  }

  // Rotating the local bounding box instead of its geometry can overstate the clip range.
  function include([min, max], mesh, matrix) {
    function point(p) {
      for (let i = 0; i < 3; i++) {
        const v = matrix ? matrix[i] * p[0] + matrix[i+4] * p[1] + matrix[i+8] * p[2] + matrix[i+12] : p[i];
        min[i] = Math.min(min[i], v);
        max[i] = Math.max(max[i], v);
      }
    }
    mesh.vertices.forEach(point);
    for (const line of mesh.lines || []) line.forEach(point);
    for (const line of mesh.edge_lines || []) line.forEach(point);
  }
  const emptyBounds = () => [[Infinity, Infinity, Infinity], [-Infinity, -Infinity, -Infinity]];
  const midpoint = (min, max) => min.map((v, i) => (v + max[i]) / 2);
  const diagonal = (min, max) => Math.hypot(max[0]-min[0], max[1]-min[1], max[2]-min[2]);
  function bounds() {
    if (!boundsCache) {
      boundsCache = emptyBounds();
      for (const {item} of visible) include(boundsCache, meshes[item.mesh], item.matrix);
      if (boundsCache[0][0] === Infinity) boundsCache = [[0, 0, 0], [0, 0, 0]];
    }
    return boundsCache;
  }

  // Subtract local and camera origins before float32 conversion to preserve small details far from zero.
  function upload(mesh) {
    const box = emptyBounds();
    include(box, mesh);
    const origin = midpoint(...box);
    const triangles = mesh.triangles.length * 3;
    const segments = lines => lines.reduce((n, line) => n + Math.max(0, line.length - 1) * 2, 0);
    const curves = segments(mesh.lines || []), edges = segments(mesh.edge_lines || []);
    const stride = mesh.triangle_colors?.length ? 9 : 6;
    const data = new Float32Array((triangles + curves + edges) * stride);
    let offset = 0;
    function vertex(p, nx, ny, nz, color) {
      for (let i = 0; i < 3; i++) data[offset++] = p[i] - origin[i];
      data[offset++] = nx;
      data[offset++] = ny;
      data[offset++] = nz;
      if (color) for (let i = 0; i < 3; i++) data[offset++] = color[i] / 255;
      else if (stride === 9) offset += 3;
    }
    mesh.triangles.forEach(([i, j, k], index) => {
      const a = mesh.vertices[i], b = mesh.vertices[j], c = mesh.vertices[k];
      const ux = b[0]-a[0], uy = b[1]-a[1], uz = b[2]-a[2];
      const vx = c[0]-a[0], vy = c[1]-a[1], vz = c[2]-a[2];
      const x = uy*vz-uz*vy, y = uz*vx-ux*vz, z = ux*vy-uy*vx;
      const length = Math.hypot(x, y, z) || 1;
      const color = mesh.triangle_colors?.[index];
      vertex(a, x/length, y/length, z/length, color);
      vertex(b, x/length, y/length, z/length, color);
      vertex(c, x/length, y/length, z/length, color);
    });
    for (const lines of [mesh.lines, mesh.edge_lines]) {
      for (const line of lines || []) {
        for (let i = 1; i < line.length; i++) {
          vertex(line[i-1], 0, 0, 1);
          vertex(line[i], 0, 0, 1);
        }
      }
    }
    const buffer = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
    gl.bufferData(gl.ARRAY_BUFFER, data, gl.STATIC_DRAW);
    return {origin, radius: diagonal(...box) / 2, buffer, stride: stride * 4, triangles, curves, edges};
  }

  function setItems(items, fit = false) {
    if (destroyed) return;
    visible.length = opaque.length = transparent.length = 0;
    boundsCache = null;
    for (const item of items) {
      if (item.hidden || item.opacity === 0) continue;
      const mesh = meshes[item.mesh];
      if (!mesh.triangles.length && !mesh.lines?.length && !mesh.edge_lines?.length) continue;
      if (!geometry.has(item.mesh)) geometry.set(item.mesh, upload(mesh));
      const shape = geometry.get(item.mesh);
      const m = item.matrix, [x, y, z] = shape.origin;
      const origin = shape.origin.map((_, i) => m[i]*x + m[i+4]*y + m[i+8]*z + m[i+12]);
      const entry = {item, shape, origin, id: visible.length + 1};
      visible.push(entry);
      if (item.opacity < 1) transparent.push(entry);
      else opaque.push(entry);
    }
    if (fit || (unfitted && visible.length)) fitView();
    else draw();
  }

  function orient() {
    const c = Math.cos(yaw), s = Math.sin(yaw), u = Math.cos(pitch), v = Math.sin(pitch);
    camera[0] = c; camera[1] = -s*v; camera[2] = s*u;
    camera[3] = s; camera[4] = c*v; camera[5] = -c*u;
    camera[6] = 0; camera[7] = u; camera[8] = v;
  }

  // Measures the model as the camera sees it. Orbiting keeps the result, so the zoom does not change.
  function fitView() {
    orient();
    // With nothing to measure, the next visible item is fitted instead.
    unfitted = !visible.length;
    if (!unfitted) {
      center = midpoint(...bounds());
      const box = emptyBounds();
      for (const {item} of visible) {
        const m = item.matrix, view = new Array(16);
        for (let row = 0; row < 3; row++) {
          for (let i = 0; i < 12; i += 4) view[i+row] = camera[row]*m[i] + camera[row+3]*m[i+1] + camera[row+6]*m[i+2];
          view[12+row] = along([m[12], m[13], m[14]], row);
        }
        include(box, meshes[item.mesh], view);
      }
      const middle = midpoint(...box);
      center = center.map((v, i) => v + middle[0]*camera[3*i] + middle[1]*camera[3*i+1] + middle[2]*camera[3*i+2]);
      const size = diagonal(...box) || 1;
      radius = size / 2;
      extent = [box[1][0]-box[0][0], box[1][1]-box[0][1]];
      // A line seen from its end is a point, which would fit at any scale.
      if (Math.max(...extent) < size * 1e-6) extent = [size, size];
    }
    zoom = 1;
    panX = panY = 0;
    draw();
  }

  function renderItem(entry, picking) {
    const {item, shape, origin} = entry;
    model.set(item.matrix);
    for (let i = 0; i < 3; i++) model[12+i] = origin[i] - center[i];
    gl.uniformMatrix4fv(uniforms.model, false, model);
    if (picking) {
      const id = entry.id;
      gl.uniform3f(uniforms.pickColor, (id & 255)/255, ((id >> 8) & 255)/255, ((id >> 16) & 255)/255);
    }
    gl.uniform1f(uniforms.opacity, item.opacity ?? 1);
    gl.uniform1i(uniforms.selected, Boolean(item.selected));
    gl.bindBuffer(gl.ARRAY_BUFFER, shape.buffer);
    const [position, normal, color] = attributes;
    gl.vertexAttribPointer(position, 3, gl.FLOAT, false, shape.stride, 0);
    gl.vertexAttribPointer(normal, 3, gl.FLOAT, false, shape.stride, 12);
    if (shape.stride === 36) {
      gl.enableVertexAttribArray(color);
      gl.vertexAttribPointer(color, 3, gl.FLOAT, false, shape.stride, 24);
    } else {
      gl.disableVertexAttribArray(color);
      const [r, g, b] = item.color;
      gl.vertexAttrib3f(color, r/255, g/255, b/255);
    }
    if (shape.triangles) {
      gl.uniform1i(uniforms.lines, false);
      gl.drawArrays(gl.TRIANGLES, 0, shape.triangles);
    }
    const lines = shape.curves + (showEdges || item.selected ? shape.edges : 0);
    if (lines) {
      gl.uniform1i(uniforms.lines, true);
      gl.drawArrays(gl.LINES, shape.triangles, lines);
    }
  }

  const along = (p, row) => (p[0]-center[0])*camera[row] + (p[1]-center[1])*camera[row+3] + (p[2]-center[2])*camera[row+6];
  const planeDistance = p => (p[0]-plane.origin[0])*plane.normal[0] + (p[1]-plane.origin[1])*plane.normal[1] + (p[2]-plane.origin[2])*plane.normal[2];
  function project(p, onSection = false) {
    if (lost || destroyed || !width || Math.abs(along(p, 2)) > depth) return null;
    // Both endpoints lie on the cut, even if the signed distance rounds below zero.
    if (!onSection && plane && planeDistance(p) * (plane.keep === 'negative' ? -1 : 1) < 0) return null;
    const x = width / 2 + panX + pixels * along(p, 0);
    const y = height / 2 + panY - pixels * along(p, 1);
    return !onSection && (x < 0 || x > width || y < 0 || y > height) ? null : [x, y];
  }

  function draw() {
    if (lost || destroyed) return;
    const ratio = Math.min(window.devicePixelRatio || 1, 2);
    width = Math.max(1, canvas.clientWidth);
    height = Math.max(1, canvas.clientHeight);
    const w = Math.max(1, Math.round(width * ratio)), h = Math.max(1, Math.round(height * ratio));
    if (canvas.width !== w) canvas.width = w;
    if (canvas.height !== h) canvas.height = h;
    const scale = coverage * Math.min(width / extent[0], height / extent[1]);
    // Keep the same point of the model in the middle when the canvas changes size.
    if (fitted) { panX *= scale / fitted; panY *= scale / fitted; }
    fitted = scale;
    pixels = zoom * fitted;
    orient();
    depth = radius;
    for (const entry of visible) {
      entry.depth = along(entry.origin, 2);
      depth = Math.max(depth, Math.abs(entry.depth) + entry.shape.radius);
    }
    depth *= 1.05;
    gl.viewport(0, 0, w, h);
    gl.clearColor(0.94, 0.96, 0.98, 1);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.uniform1i(uniforms.picking, false);
    gl.uniformMatrix3fv(uniforms.camera, false, camera);
    gl.uniform3f(uniforms.scale, 2*pixels/width, 2*pixels/height, -1/depth);
    gl.uniform2f(uniforms.pan, 2*panX/width, -2*panY/height);
    if (plane) {
      const k = (plane.keep === 'negative' ? -1 : 1) / depth;
      const [x, y, z] = plane.normal;
      gl.uniform4f(uniforms.clipPlane, x*k, y*k, z*k, -planeDistance(center)*k);
    } else gl.uniform4f(uniforms.clipPlane, 0, 0, 0, 0);
    for (const entry of opaque) renderItem(entry, false);
    if (transparent.length) {
      gl.enable(gl.BLEND);
      gl.depthMask(false);
      transparent.sort((a, b) => a.depth - b.depth);
      for (const entry of transparent) renderItem(entry, false);
      gl.depthMask(true);
      gl.disable(gl.BLEND);
    }
    options.onDraw?.();
  }

  // A separate single-sample framebuffer prevents antialiasing from mixing adjacent IDs.
  function pick(px, py) {
    if (!options.onPick || lost || destroyed) return;
    if (!pickTarget) {
      const packed = gl.getParameter(gl.DEPTH_BITS) > 16;
      const framebuffer = gl.createFramebuffer(), color = gl.createTexture(), depth = gl.createRenderbuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
      gl.bindTexture(gl.TEXTURE_2D, color);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, color, 0);
      gl.bindRenderbuffer(gl.RENDERBUFFER, depth);
      gl.renderbufferStorage(gl.RENDERBUFFER, packed ? gl.DEPTH_STENCIL : gl.DEPTH_COMPONENT16, 1, 1);
      gl.framebufferRenderbuffer(gl.FRAMEBUFFER, packed ? gl.DEPTH_STENCIL_ATTACHMENT : gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, depth);
      pickTarget = {framebuffer, color, depth};
    } else gl.bindFramebuffer(gl.FRAMEBUFFER, pickTarget.framebuffer);
    const x = Math.floor(px * canvas.width / width), y = Math.floor(py * canvas.height / height);
    gl.viewport(-x, y + 1 - canvas.height, canvas.width, canvas.height);
    gl.disable(gl.DITHER);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.uniform1i(uniforms.picking, true);
    for (const entry of visible) renderItem(entry, true);
    const pixel = new Uint8Array(4);
    gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pixel);
    gl.enable(gl.DITHER);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, canvas.width, canvas.height);
    const id = pixel[0] + pixel[1]*256 + pixel[2]*65536;
    options.onPick(visible[id-1]?.item.key ?? null);
  }

  function zoomAt(factor, x, y) {
    const next = Math.min(100, Math.max(0.05, zoom * factor));
    panX += (x - width/2 - panX) * (1 - next/zoom);
    panY += (y - height/2 - panY) * (1 - next/zoom);
    zoom = next;
  }
  const events = new AbortController();
  function on(type, handler, passive = false) {
    canvas.addEventListener(type, handler, {signal: events.signal, passive});
  }
  const pointers = new Map();
  canvas.tabIndex = 0;
  canvas.style.touchAction = 'none';
  on('contextmenu', e => e.preventDefault());
  on('pointerdown', e => {
    if (lost || pointers.size >= 2) return;
    canvas.focus({preventScroll: true});
    canvas.setPointerCapture(e.pointerId);
    const pan = e.shiftKey || e.button !== 0;
    pointers.set(e.pointerId, {x: e.clientX, y: e.clientY, pan, tap: !pan});
    if (pointers.size === 2) for (const p of pointers.values()) p.tap = false;
    canvas.style.cursor = 'grabbing';
  });
  on('pointermove', e => {
    const p = pointers.get(e.pointerId);
    if (!p) return;
    const dx = e.clientX - p.x, dy = e.clientY - p.y;
    if (p.tap && Math.hypot(dx, dy) < 4) return;
    p.tap = false;
    if (pointers.size === 2) {
      const [a, b] = pointers.values(), other = p === a ? b : a;
      const before = Math.hypot(p.x - other.x, p.y - other.y);
      const after = Math.hypot(e.clientX - other.x, e.clientY - other.y);
      const rect = canvas.getBoundingClientRect();
      if (before && after) zoomAt(after / before, (p.x + other.x)/2 - rect.left, (p.y + other.y)/2 - rect.top);
      panX += dx/2;
      panY += dy/2;
    } else if (p.pan || e.shiftKey) {
      panX += dx;
      panY += dy;
    } else {
      yaw += dx * 0.01;
      pitch += dy * 0.01;
      options.onOrbit?.();
    }
    p.x = e.clientX;
    p.y = e.clientY;
    draw();
  });
  function release(e) {
    const p = pointers.get(e.pointerId);
    pointers.delete(e.pointerId);
    if (!pointers.size) canvas.style.cursor = 'grab';
    if (e.type === 'pointerup' && p?.tap && Math.hypot(e.clientX - p.x, e.clientY - p.y) < 4) {
      const rect = canvas.getBoundingClientRect();
      pick(e.clientX - rect.left, e.clientY - rect.top);
    }
  }
  function cancel() {
    for (const id of pointers.keys()) if (canvas.hasPointerCapture(id)) canvas.releasePointerCapture(id);
    pointers.clear();
    canvas.style.cursor = 'grab';
  }
  for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) on(type, release);
  on('blur', cancel);
  on('wheel', e => {
    e.preventDefault();
    const delta = e.deltaY * (e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? height : 1);
    zoomAt(Math.exp(-delta * 0.001), e.offsetX, e.offsetY);
    draw();
  });
  on('keydown', e => {
    if (e.altKey || e.ctrlKey || e.metaKey || lost) return;
    const dx = Number(e.key === 'ArrowRight') - Number(e.key === 'ArrowLeft');
    const dy = Number(e.key === 'ArrowDown') - Number(e.key === 'ArrowUp');
    if (dx || dy) {
      if (e.shiftKey) { panX += 24*dx; panY += 24*dy; }
      else { yaw += dx*Math.PI/24; pitch += dy*Math.PI/24; options.onOrbit?.(); }
    } else if (['+', '=', '-', '_'].includes(e.key)) {
      zoomAt(e.key === '+' || e.key === '=' ? 1.2 : 1/1.2, width/2, height/2);
    } else if (['Home', 'f', 'F', '0'].includes(e.key)) {
      e.preventDefault();
      return fitView();
    } else if (options.onPick && e.key === 'Escape') {
      return options.onPick(null);
    } else if (options.onPick && visible.length && (e.key === '[' || e.key === ']')) {
      e.preventDefault();
      const current = visible.findIndex(entry => entry.item.selected);
      const i = e.key === ']' ? current + 1 : Math.max(0, current) - 1;
      return options.onPick(visible[(i + visible.length) % visible.length].item.key);
    } else return;
    e.preventDefault();
    draw();
  });

  on('webglcontextlost', e => {
    e.preventDefault();
    lost = true;
    cancel();
  });
  on('webglcontextrestored', () => {
    lost = false;
    geometry.clear();
    pickTarget = null;
    initialize();
    setItems(visible.map(entry => entry.item));
  });
  initialize();
  const observer = new ResizeObserver(draw);
  observer.observe(canvas);
  return {
    setItems, bounds, project, draw, fit: fitView,
    towardsEye: () => [camera[2], camera[5], camera[8]],
    view(name) { [yaw, pitch] = presets[name]; fitView(); },
    edges(enabled) { showEdges = enabled; draw(); },
    clip(value) { plane = value; draw(); },
    destroy() {
      if (destroyed) return;
      destroyed = true;
      cancel();
      observer.disconnect();
      events.abort();
      for (const shape of geometry.values()) gl.deleteBuffer(shape.buffer);
      geometry.clear();
      gl.useProgram(null);
      gl.deleteProgram(program);
      if (pickTarget) {
        gl.deleteFramebuffer(pickTarget.framebuffer);
        gl.deleteTexture(pickTarget.color);
        gl.deleteRenderbuffer(pickTarget.depth);
      }
    }
  };
}
