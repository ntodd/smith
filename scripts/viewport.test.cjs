const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFile } = require('node:fs/promises');
const { join } = require('node:path');
const { chromium } = require('playwright');

async function pixels(canvas) {
  const png = await canvas.screenshot();
  return canvas.evaluate(async (_, base64) => {
    const image = new Image();
    image.src = 'data:image/png;base64,' + base64;
    await image.decode();
    const copy = document.createElement('canvas');
    const w = copy.width = image.width;
    const h = copy.height = image.height;
    const ctx = copy.getContext('2d');
    ctx.drawImage(image, 0, 0);
    const p = ctx.getImageData(0, 0, w, h).data;
    const count = { red: 0, blue: 0, ink: 0 };
    for (let i = 0; i < p.length; i += 4) {
      if (p[i] - p[i + 2] > 35) count.red++;
      if (p[i + 2] - p[i] > 35) count.blue++;
      if (Math.abs(p[i] - p[0]) > 20) count.ink++;
    }
    return count;
  }, png.toString('base64'));
}

test('Kino and documentation inputs render real parts, colored layers and paths', async t => {
  const browser = await chromium.launch({args: ['--enable-unsafe-swiftshader']});
  t.after(() => browser.close());
  const page = await browser.newPage({viewport: {width: 750, height: 600}});
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  await page.route('https://preview.test/**', route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    if (!file) return route.fulfill({contentType: 'text/html', body: '<main></main>'});
    return route.fulfill({path: join('priv/kino', file), contentType: 'text/javascript'});
  });
  for (const name of ['components', 'simple', 'painted', 'curve']) {
    const data = JSON.parse(await readFile(join(process.env.REVIEW_DIR, name + '.json')));
    if (name === 'components') {
      const first = data.items[0];
      data.meshes.empty = {vertices: [], triangles: [], lines: []};
      data.items.push({...first, key: 'empty-difference', mesh: 'empty'});
    }
    await page.goto('https://preview.test/');
    await page.evaluate(async data => {
      const {init} = await import('./main.js');
      init({root: document.querySelector('main')}, data);
    }, data);
    const canvas = page.locator('canvas');
    const counts = await pixels(canvas);
    assert.ok(counts.ink > 60, `${name}: ${JSON.stringify(counts)}`);
    if (name === 'painted') assert.ok(counts.red > 1000 && counts.blue > 1000);
    if (name === 'components') {
      assert.equal(data.items[0].mesh, data.items[1].mesh);
      const {width, height} = await canvas.boundingBox();
      await canvas.click({position: {x: width/2 - 90, y: height/2}});
      await page.getByText(/Selected: first/).waitFor({timeout: 4000});
      const before = await canvas.screenshot();
      await page.getByLabel('View', {exact: true}).selectOption('front');
      assert.notDeepEqual(await canvas.screenshot(), before);
      await page.getByRole('button', {name: 'Edges'}).click();
      assert.equal(await page.getByRole('button', {name: 'Edges'}).getAttribute('aria-pressed'), 'true');
      const file = page.waitForEvent('download');
      await page.getByRole('button', {name: 'Download PNG'}).click();
      assert.match((await file).suggestedFilename(), /\.png$/);
    }
  }
  assert.deepEqual(errors, []);
});
