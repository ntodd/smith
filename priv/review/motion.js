export function poseMatrices(scene, values) {
  // Column-major rigid transforms: directions have w=0 and the origin has w=1.
  function compose(a, b) {
    const out = new Array(16);
    for (let col = 0; col < 16; col += 4) {
      for (let row = 0; row < 3; row++) {
        out[col + row] = a[row] * b[col] + a[4 + row] * b[col + 1] +
          a[8 + row] * b[col + 2] + (col === 12 ? a[12 + row] : 0);
      }
      out[col + 3] = col === 12 ? 1 : 0;
    }
    return out;
  }

  // Right multiplication rotates two local basis columns, leaving the pivot fixed.
  function rotate(m, a, b, degrees) {
    if (!degrees) return;
    const radians = degrees * Math.PI / 180;
    const c = Math.cos(radians), s = Math.sin(radians);
    for (let row = 0; row < 3; row++) {
      const x = m[a + row], y = m[b + row];
      m[a + row] = c * x + s * y;
      m[b + row] = c * y - s * x;
    }
  }

  function move(m, q, reverse) {
    const dz = reverse ? -q.offset : q.offset;
    if (dz) {
      for (let row = 0; row < 3; row++) m[12 + row] += dz * m[8 + row];
    }
    // Ball coordinates are fixed-axis Z·Y·X. Reversing the edge inverts the product.
    const z = q.angle ?? q.z;
    if (reverse) {
      rotate(m, 4, 8, -q.x);
      rotate(m, 8, 0, -q.y);
      rotate(m, 0, 4, -z);
    } else {
      rotate(m, 0, 4, z);
      rotate(m, 8, 0, q.y);
      rotate(m, 4, 8, q.x);
    }
  }

  const coordinates = new Map();
  for (const {id, joint, coordinate, value, min, max} of scene.controls) {
    const current = min !== max && Object.hasOwn(values, id) ? values[id] : value;
    let q = coordinates.get(joint);
    if (!q) {
      q = {changed: false, offset: 0, x: 0, y: 0, z: 0};
      coordinates.set(joint, q);
    }
    q[coordinate] = current;
    if (current !== value) q.changed = true;
  }

  const deltas = new Map();
  const poses = new Map();
  for (const group of scene.motion) {
    const q = coordinates.get(group.joint);
    let delta = deltas.get(group.parent);
    if (q.changed) {
      const frame = delta ? compose(delta, group.from) : group.from.slice();
      move(frame, q, group.reverse);
      delta = compose(frame, group.inverse);
    }
    if (delta) {
      deltas.set(group.joint, delta);
      for (const key of group.members) poses.set(key, delta);
    }
  }

  for (const {key, matrix} of scene.items) {
    const delta = poses.get(key);
    poses.set(key, delta ? compose(delta, matrix) : matrix);
  }
  return poses;
}
