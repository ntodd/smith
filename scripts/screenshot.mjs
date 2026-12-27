import { inflateSync } from 'node:zlib';

// Browser screenshots can capture the cleared canvas before its first frame,
// especially in a background tab. Reject blank frames rather than an old image.
export function hasContent(png) {
  const chunks = [];
  let width, height, channels;
  for (let offset = 8; offset < png.length;) {
    const size = png.readUInt32BE(offset), tag = png.toString('ascii', offset + 4, offset + 8);
    const data = png.subarray(offset + 8, offset + 8 + size);
    if (tag === 'IHDR') {
      width = data.readUInt32BE(0); height = data.readUInt32BE(4);
      if (data[8] !== 8 || ![2, 6].includes(data[9])) throw new Error('Unsupported screenshot PNG format');
      channels = data[9] === 6 ? 4 : 3;
    }
    if (tag === 'IDAT') chunks.push(data);
    offset += size + 12;
  }
  const pixels = inflateSync(Buffer.concat(chunks));
  const stride = width * channels;
  let previous = Buffer.alloc(stride), background, visible = 0;
  const paeth = (a,b,c) => { const p=a+b-c, x=Math.abs(p-a), y=Math.abs(p-b), z=Math.abs(p-c); return x<=y && x<=z ? a : y<=z ? b : c; };
  for (let y = 0; y < height; ++y) {
    const start = y * (stride + 1), filter = pixels[start];
    const row = Buffer.from(pixels.subarray(start + 1, start + 1 + stride));
    for (let x = 0; x < stride; ++x) {
      const left = x >= channels ? row[x-channels] : 0, above = previous[x], upperLeft = x >= channels ? previous[x-channels] : 0;
      row[x] = (row[x] + [0, left, above, Math.floor((left+above)/2), paeth(left,above,upperLeft)][filter]) & 255;
    }
    // The viewer frames the model with a margin. Compare to that corner,
    // including opacity, so a neutral material on a clear canvas counts.
    background ??= row.subarray(0, channels);
    const bgAlpha = background[3] ?? 255;
    for (let x = 0; x < stride; x += channels) {
      const alpha = channels === 4 ? row[x + 3] : 255;
      if (Math.abs(alpha - bgAlpha) > 20 ||
          Math.abs(row[x] * alpha - background[0] * bgAlpha) > 20 * 255 ||
          Math.abs(row[x+1] * alpha - background[1] * bgAlpha) > 20 * 255 ||
          Math.abs(row[x+2] * alpha - background[2] * bgAlpha) > 20 * 255) visible++;
    }
    previous = row;
  }
  return visible > 1000;
}
