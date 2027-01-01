// Count-prefixed paths keep unrelated native edges separate, even when endpoints coincide.
function unpackReview(mesh) {
  function bytes(text) {
    const raw = atob(text);
    const out = new Uint8Array(raw.length);
    for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
    return new DataView(out.buffer);
  }
  function point(buffer, i) {
    return [buffer.getFloat64(i, true), buffer.getFloat64(i + 8, true), buffer.getFloat64(i + 16, true)];
  }
  function lines(text) {
    const data = bytes(text), paths = [];
    for (let i = 0; i < data.byteLength;) {
      const n = data.getUint32(i, true), path = [];
      i += 4;
      for (let j = 0; j < n; j++, i += 24) path.push(point(data, i));
      paths.push(path);
    }
    return paths;
  }
  const v = bytes(mesh.vertices), t = bytes(mesh.triangles);
  const vertices = [], triangles = [];
  for (let i = 0; i < v.byteLength; i += 24) vertices.push(point(v, i));
  for (let i = 0; i < t.byteLength; i += 12) {
    triangles.push([t.getUint32(i, true), t.getUint32(i + 4, true), t.getUint32(i + 8, true)]);
  }
  const unpacked = {vertices, triangles, lines: lines(mesh.lines), edge_lines: lines(mesh.edge_lines)};
  if (mesh.triangle_colors) {
    const c = bytes(mesh.triangle_colors);
    unpacked.triangle_colors = triangles.map((_, i) => [0, 1, 2].map(k => c.getUint8(3 * i + k)));
  }
  return unpacked;
}

async function bootReview() {
  const root = document.getElementById('review');
  const payload = document.getElementById('payload');
  try {
    const compressed = Uint8Array.from(atob(payload.textContent), c => c.charCodeAt(0));
    payload.remove();
    const stream = new Blob([compressed]).stream().pipeThrough(new DecompressionStream('gzip'));
    const data = await new Response(stream).json();
    for (const key in data.meshes) data.meshes[key] = unpackReview(data.meshes[key]);
    mountReview(root, data);
    document.body.dataset.ready = 'true';
  } catch (error) {
    console.error(error);
    const message = document.createElement('p');
    message.setAttribute('role', 'alert');
    message.textContent = 'This review could not be opened. Use a current WebGL browser or request a new export.';
    root.replaceChildren(message);
  }
}
bootReview();
