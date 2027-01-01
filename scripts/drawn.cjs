const assert = require('node:assert/strict');

// The box around everything drawn on a WebGL canvas, in CSS pixels. Controls and notes that
// lie over the canvas do not count. Null if nothing is drawn. Two frames let a resize reach the viewport first.
const drawn = canvas => canvas.evaluate(async c => {
  for (let i = 0; i < 2; i++) await new Promise(requestAnimationFrame);
  const {width, height} = c;
  const copy = Object.assign(document.createElement('canvas'), {width, height});
  const ctx = copy.getContext('2d');
  ctx.drawImage(c, 0, 0);
  const data = ctx.getImageData(0, 0, width, height).data;
  const background = [240, 245, 250];
  let left = width, right = 0, top = height, bottom = 0;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = 4 * (y * width + x);
      if (background.every((v, j) => Math.abs(data[i + j] - v) < 8)) continue;
      left = Math.min(left, x);
      right = Math.max(right, x + 1);
      top = Math.min(top, y);
      bottom = Math.max(bottom, y + 1);
    }
  }
  if (right === 0) return null;
  const kx = c.clientWidth / width, ky = c.clientHeight / height;
  return {left: left * kx, right: right * kx, top: top * ky, bottom: bottom * ky,
    width: (right - left) * kx, height: (bottom - top) * ky,
    canvas: {width: c.clientWidth, height: c.clientHeight}};
});

// Fills the limiting axis, leaves room on all sides and is centered.
function assertFits(box, label) {
  const text = `${label}: ${JSON.stringify(box)}`;
  const coverage = Math.max(box.width / box.canvas.width, box.height / box.canvas.height);
  assert.ok(coverage >= 0.8 && coverage <= 0.92, `coverage ${coverage.toFixed(3)}, ${text}`);
  const x = (box.left + box.right - box.canvas.width) / 2;
  const y = (box.top + box.bottom - box.canvas.height) / 2;
  assert.ok(Math.abs(x) <= 1.5 && Math.abs(y) <= 1.5, `off center by ${x}, ${y}, ${text}`);
}

module.exports = {drawn, assertFits};
