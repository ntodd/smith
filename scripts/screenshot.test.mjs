import assert from 'node:assert/strict';
import { test } from 'node:test';
import { crc32, deflateSync } from 'node:zlib';
import { hasContent } from './screenshot.mjs';

// Exercise the viewer's RGB and RGBA scanlines with a 40 × 40 foreground.
function frame(background, foreground) {
  const channels = background.length;
  const stride = 64 * channels + 1;
  const rows = Buffer.alloc(64 * stride);
  for (let y = 0; y < 64; y++) {
    for (let x = 0; x < 64; x++) {
      const inside = x >= 12 && x < 52 && y >= 12 && y < 52;
      rows.set(inside ? foreground : background, stride * y + 1 + x * channels);
    }
  }
  const png = Buffer.from('89504e470d0a1a0a', 'hex');
  const ihdr = Buffer.from('00000040000000400802000000', 'hex');
  if (channels === 4) ihdr[9] = 6;
  const chunk = (tag, data) => {
    const header = Buffer.alloc(8);
    header.writeUInt32BE(data.length);
    header.write(tag, 4);
    const checksum = Buffer.alloc(4);
    checksum.writeUInt32BE(crc32(data, crc32(tag)));
    return Buffer.concat([header, data, checksum]);
  };
  return Buffer.concat([png, chunk('IHDR', ihdr), chunk('IDAT', deflateSync(rows)), chunk('IEND', Buffer.alloc(0))]);
}

test('black on transparent and white on gray are valid previews', () => {
  assert.ok(hasContent(frame([0, 0, 0, 0], [0, 0, 0, 255])));
  assert.ok(hasContent(frame([160, 160, 160], [255, 255, 255])));
  assert.ok(hasContent(frame([255, 255, 255], [22, 135, 160])));
});

test('empty frames are rejected even with tinted or invisible RGB channels', () => {
  assert.equal(hasContent(frame([15, 30, 90], [15, 30, 90])), false);
  assert.equal(hasContent(frame([0, 0, 0, 0], [255, 0, 0, 0])), false);
});
