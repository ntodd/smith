const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFile } = require('node:fs/promises');
const { join } = require('node:path');
const { chromium } = require('playwright');
const { drawn, assertFits } = require('./drawn.cjs');

const fixture = async name => JSON.parse(await readFile(join(process.env.REVIEW_DIR, name + '.json')));
const sizes = [[1000, 250], [250, 1000], [600, 600]];

async function open(t, viewport) {
  const browser = await chromium.launch({args: ['--enable-unsafe-swiftshader']});
  const page = await browser.newPage({viewport});
  page.setDefaultTimeout(8000);
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  t.after(async () => {
    await browser.close();
    assert.deepEqual(errors, []);
  });
  await page.route('https://preview.test/**', route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    if (!file) return route.fulfill({contentType: 'text/html', body: '<main></main>'});
    return route.fulfill({path: join('priv/kino', file), contentType: 'text/javascript'});
  });
  await page.goto('https://preview.test/');
  return page;
}

const preview = (page, data) => page.evaluate(async data => {
  const {init} = await import('./main.js');
  init({root: document.querySelector('main')}, data);
}, data);

const resize = (canvas, [width, height]) => canvas.evaluate((c, size) => Object.assign(c.style, size),
  {width: width + 'px', height: height + 'px', flex: 'none'});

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
  const page = await open(t, {width: 750, height: 600});
  for (const name of ['components', 'simple', 'painted', 'curve']) {
    const data = await fixture(name);
    if (name === 'components') {
      const first = data.items[0];
      data.meshes.empty = {vertices: [], triangles: [], lines: []};
      data.items.push({...first, key: 'empty-difference', mesh: 'empty'});
    }
    await page.goto('https://preview.test/');
    await preview(page, data);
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
});

test('wide and tall models fill the limiting canvas axis in every Kino view', async t => {
  const page = await open(t, {width: 1100, height: 1100});
  for (const name of ['wide', 'tall']) {
    await page.goto('https://preview.test/');
    await preview(page, await fixture(name));
    const canvas = page.locator('canvas');
    assertFits(await drawn(canvas), `${name} initially`);
    for (const size of sizes) {
      await page.getByLabel('View', {exact: true}).selectOption('front');
      await resize(canvas, size);
      const front = await drawn(canvas);
      assertFits(front, `${name} front ${size}`);
      const ratio = name === 'wide' ? front.width / front.height : front.height / front.width;
      assert.ok(Math.abs(ratio - 400 / 32) < 1, `scaled unevenly: ${ratio}`);
      const long = name === 'wide' ? size[0] > size[1] : size[1] > size[0];
      if (long) await canvas.screenshot({path: join(process.env.REVIEW_DIR, `Kino-${name}.png`)});
      for (const view of ['isometric', 'top', 'right']) {
        await page.getByLabel('View', {exact: true}).selectOption(view);
        assertFits(await drawn(canvas), `${name} ${view} ${size}`);
      }
      await canvas.press('ArrowLeft');
      await canvas.press('ArrowDown');
      await canvas.press('f');
      assertFits(await drawn(canvas), `${name} orbited, then fitted, ${size}`);
    }
  }
});

// Drives the shared viewport directly, with meshes the fixtures do not cover.
async function scene(t, size) {
  const page = await open(t, {width: 1100, height: 1100});
  await page.evaluate(async size => {
    const {createViewport} = await import('./viewport.js');
    const canvas = document.createElement('canvas');
    Object.assign(canvas.style, {display: 'block', width: size[0] + 'px', height: size[1] + 'px'});
    document.querySelector('main').append(canvas);
    const box = ([a, b, c], [d, e, f]) => ({
      vertices: [[a,b,c], [d,b,c], [d,e,c], [a,e,c], [a,b,f], [d,b,f], [d,e,f], [a,e,f]],
      triangles: [[0,2,1], [0,3,2], [4,5,6], [4,6,7], [0,1,5], [0,5,4],
        [1,2,6], [1,6,5], [2,3,7], [2,7,6], [3,0,4], [3,4,7]]
    });
    const far = 1e6;
    const meshes = {
      bar: box([0, 0, 0], [400, 12, 32]),
      cube: box([0, 0, 0], [20, 20, 20]),
      remote: box([900, 900, 900], [1000, 1000, 1000]),
      spike: {vertices: [[far, far, 0], [far + 40, far, 0], [far, far + 9, 0], [far, far, 7]],
        triangles: [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]]},
      sheet: {vertices: [[0, 0, 0], [30, 0, 0], [30, 20, 0], [0, 20, 0]], triangles: [[0, 1, 2], [0, 2, 3]],
        edge_lines: [[[0, 0, 0], [30, 0, 0], [30, 20, 0], [0, 20, 0], [0, 0, 0]]]},
      wire: {vertices: [[0, 0, 0], [50, 0, 0]], triangles: [], lines: [[[0, 0, 0], [50, 0, 0]]]}
    };
    window.item = (mesh, options = {}) => ({key: mesh, mesh, color: [40, 120, 200],
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], ...options});
    window.picked = [];
    window.viewport = createViewport(canvas, meshes, {onPick: key => window.picked.push(key)});
    // Three perpendicular 1 mm steps keep the sum of their squared lengths in every orientation.
    window.zoomLevel = at => {
      const from = viewport.project(at, true);
      const steps = [0, 1, 2].map(i => viewport.project(at.map((v, j) => v + Number(i === j)), true));
      return Math.sqrt(steps.reduce((sum, p) => sum + (p[0]-from[0])**2 + (p[1]-from[1])**2, 0) / 2);
    };
  }, size);
  return {page, canvas: page.locator('canvas')};
}

test('fitting uses only visible geometry and centers its projection', async t => {
  const {page, canvas} = await scene(t, [800, 400]);
  await page.evaluate(() => viewport.setItems([item('cube'), item('remote', {hidden: true}), item('remote', {opacity: 0})], true));
  assertFits(await drawn(canvas), 'cube beside hidden parts');
  await page.evaluate(() => viewport.setItems([item('cube'), item('remote')], true));
  assertFits(await drawn(canvas), 'both parts');
  // The projected box of an irregular part is not centered on its world box.
  for (const view of ['isometric', 'front', 'top', 'right']) {
    await page.evaluate(view => { viewport.setItems([item('spike')]); viewport.view(view); }, view);
    assertFits(await drawn(canvas), `spike ${view}`);
  }
  // A quarter turn about Z makes the bar deep instead of wide.
  await page.evaluate(() => {
    viewport.setItems([item('bar', {matrix: [0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 70, -30, 5, 1]})]);
    viewport.view('right');
  });
  const turned = await drawn(canvas);
  assertFits(turned, 'rotated bar');
  assert.ok(turned.width > 640);
});

test('edge-on, end-on and empty scenes have a finite scale', async t => {
  const {page, canvas} = await scene(t, [500, 500]);
  await page.evaluate(() => { viewport.edges(true); viewport.setItems([item('sheet')]); viewport.view('front'); });
  const edge = await drawn(canvas);
  assertFits(edge, 'sheet seen edge-on');
  assert.ok(edge.height <= 3);
  await page.evaluate(() => { viewport.setItems([item('wire')]); viewport.view('right'); });
  const endOn = await page.evaluate(() => zoomLevel([25, 0, 0]));
  assert.ok(endOn > 1 && endOn < 20, `end-on scale ${endOn}`);

  // Fitting nothing takes effect when something is shown, even from another side.
  await page.evaluate(() => { viewport.setItems([item('bar')]); viewport.view('right'); });
  await page.evaluate(() => { viewport.setItems([item('bar', {hidden: true})]); viewport.view('front'); });
  assert.equal(await drawn(canvas), null);
  assert.deepEqual(await page.evaluate(() => viewport.bounds()), [[0, 0, 0], [0, 0, 0]]);
  await page.evaluate(() => viewport.setItems([item('bar')]));
  assertFits(await drawn(canvas), 'shown after fitting an empty scene');
});

test('orbit, redraws and resizing keep a chosen zoom and pan', async t => {
  const {page, canvas} = await scene(t, [1000, 250]);
  await page.evaluate(() => { viewport.setItems([item('bar')]); viewport.view('right'); });
  const center = [200, 6, 16];
  const level = () => page.evaluate(p => zoomLevel(p), center);
  const fitted = await level();
  for (const key of ['ArrowRight', 'ArrowRight', 'ArrowUp', 'ArrowLeft', 'ArrowDown']) {
    await canvas.press(key);
    assert.ok(Math.abs(await level() / fitted - 1) < 1e-4, `${key} changed the zoom`);
  }
  await page.evaluate(() => viewport.view('front'));
  const front = await level();
  for (const key of ['+', '+', 'Shift+ArrowRight', 'Shift+ArrowRight', 'Shift+ArrowDown']) await canvas.press(key);
  const state = () => page.evaluate(p => {
    const [x, y] = viewport.project(p, true), c = document.querySelector('canvas'), zoom = zoomLevel(p);
    return [zoom, (x - c.clientWidth / 2) / zoom, (y - c.clientHeight / 2) / zoom];
  }, center);
  const near = (a, b) => assert.ok(a.every((v, i) => Math.abs(v - b[i]) < 1e-3), `${a} and ${b}`);
  const chosen = await state();
  assert.ok(Math.abs(chosen[0] / front - 1.44) < 1e-4);
  assert.ok(chosen[1] > 5 && chosen[2] > 2);
  await page.evaluate(() => {
    viewport.setItems([item('bar', {selected: true}), item('remote', {hidden: true})]);
    viewport.edges(true);
    viewport.clip({origin: [0, 6, 0], normal: [0, 1, 0], keep: 'positive'});
    viewport.draw();
  });
  near(await state(), chosen);
  // The model scales with the canvas around the same point.
  await resize(canvas, [500, 250]);
  await drawn(canvas);
  const [zoom, ...offset] = await state();
  assert.ok(Math.abs(zoom / chosen[0] - 0.5) < 1e-4);
  near(offset, chosen.slice(1));
  await resize(canvas, [1000, 250]);
  await drawn(canvas);
  near(await state(), chosen);
});

test('projection, picking and depth stay exact after a fit', async t => {
  const {page, canvas} = await scene(t, [1000, 250]);
  const corners = [0, 400].flatMap(x => [0, 12].flatMap(y => [0, 32].map(z => [x, y, z])));
  for (const size of sizes) {
    await resize(canvas, size);
    for (const view of ['front', 'right', 'isometric']) {
      await page.evaluate(view => { viewport.setItems([item('bar')]); viewport.view(view); }, view);
      const box = await drawn(canvas);
      const points = await page.evaluate(points => points.map(p => viewport.project(p)), corners);
      assert.ok(points.every(Boolean), `${view} ${size} dropped a corner`);
      const xs = points.map(p => p[0]), ys = points.map(p => p[1]);
      for (const [a, b] of [[Math.min(...xs), box.left], [Math.max(...xs), box.right],
        [Math.min(...ys), box.top], [Math.max(...ys), box.bottom]]) {
        assert.ok(Math.abs(a - b) <= 1.5, `${view} ${size}: projected ${a}, drawn ${b}`);
      }
      const middle = {x: size[0] / 2, y: size[1] / 2};
      await page.evaluate(() => { window.picked.length = 0; });
      await canvas.click({position: middle});
      await canvas.click({position: {x: 2, y: 2}});
      assert.deepEqual(await page.evaluate(() => window.picked), ['bar', null], `${view} ${size}`);
    }
  }
  // From an end view, 200 mm of bar lies on each side of a 32 mm frame. Orbiting must not cut it off.
  await page.evaluate(() => viewport.view('right'));
  for (let i = 0; i < 12; i++) await canvas.press('ArrowLeft');
  assert.ok(await page.evaluate(() => [0, 400].every(x => viewport.project([x, 6, 16], true))));
});
