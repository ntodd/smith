const { test } = require('node:test');
const assert = require('node:assert/strict');
const { join } = require('node:path');
const { pathToFileURL } = require('node:url');
const { chromium } = require('playwright');

async function open(t, file, options = {}, args = []) {
  const browser = await chromium.launch({args: ['--enable-unsafe-swiftshader', ...args]});
  const page = await browser.newPage({...options, offline: true});
  page.setDefaultTimeout(8000);
  const errors = [];
  const url = pathToFileURL(join(process.env.REVIEW_DIR, file + '.html')).href;
  page.on('request', r => { if (r.url() !== url) errors.push(r.url()); });
  page.on('pageerror', e => errors.push(e.message));
  t.after(async () => {
    await browser.close();
    assert.deepEqual(errors, []);
  });
  await page.goto(url);
  await page.locator('body[data-ready]').waitFor();
  return page;
}

const button = (page, name) => page.getByRole('button', {name, exact: true});
const snap = (page, name) => page.screenshot({path: join(process.env.REVIEW_DIR, name + '.png')});
const pixels = canvas => canvas.evaluate(c => c.toDataURL());

test('file:// with networking disabled: literal title, camera, section, edges, fullscreen, PNG', async t => {
  const page = await open(t, 'Plate');
  assert.equal(await page.locator('h1').textContent(), 'Plate </script><script>window.injected = true</script> · Ω');
  assert.equal(await page.evaluate(() => window.injected), undefined);
  const canvas = page.locator('canvas');
  const initial = await pixels(canvas);
  await button(page, 'Top').click();
  const top = await pixels(canvas);
  assert.notDeepEqual(top, initial);
  await button(page, 'Edges').click();
  const edges = await pixels(canvas);
  assert.notDeepEqual(edges, top);
  await button(page, 'Clip').click();
  await page.getByLabel('Clipping plane').selectOption('x');
  const half = await pixels(canvas);
  assert.notDeepEqual(half, edges);
  await button(page, 'Flip side').click();
  assert.notDeepEqual(await pixels(canvas), half);
  await button(page, 'Clip').click();
  await button(page, 'Fullscreen').click();
  await page.waitForFunction(() => Boolean(document.fullscreenElement));
  await button(page, 'Exit fullscreen').click();
  const saved = page.waitForEvent('download');
  await button(page, 'Save PNG').click();
  const png = await require('node:fs/promises').readFile(await (await saved).path());
  assert.equal(png.readUInt32BE(), 0x89504e47);
  assert.ok(png.byteLength > 3000);
  await canvas.press('ArrowRight');
  assert.equal(await button(page, 'Top').getAttribute('aria-pressed'), 'false');
  await snap(page, 'Plate');
});

test('mobile: a two-finger gesture zooms and pans; the toolbar stays reachable', async t => {
  const page = await open(t, 'Plate', {viewport: {width: 375, height: 710}, hasTouch: true, isMobile: true});
  const canvas = page.locator('canvas');
  const initial = await pixels(canvas);
  const {x, y, width, height} = await canvas.boundingBox();
  const client = await page.context().newCDPSession(page);
  const gesture = (type, xs) => client.send('Input.dispatchTouchEvent', {type,
    touchPoints: xs.map((p, id) => ({id, x: x + width * p, y: y + height / 2}))});
  await gesture('touchStart', [0.38, 0.59]);
  await gesture('touchMove', [0.2, 0.8]);
  await gesture('touchEnd', []);
  assert.notDeepEqual(await pixels(canvas), initial);
  await button(page, 'Fit model').tap();
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), 375);
  await snap(page, 'Plate-mobile');
});

test('model picking, nested visibility and independent layouts', async t => {
  const page = await open(t, 'Assembly');
  const canvas = page.locator('canvas');
  await button(page, 'Top').click();
  const installed = await canvas.screenshot();
  const {width, height} = await canvas.boundingBox();
  await canvas.click({position: {x: width / 2, y: height / 2}});
  assert.equal(await button(page, 'Carriage').getAttribute('aria-pressed'), 'true');
  await button(page, 'Isolate').click();
  const isolated = await canvas.screenshot();
  assert.notDeepEqual(isolated, installed);
  assert.equal(await page.getByLabel('Show base', {exact: true}).isChecked(), false);
  await button(page, 'Translucent').click();
  assert.notDeepEqual(await canvas.screenshot(), isolated);
  await button(page, 'Show all').click();
  await button(page, 'Carriage').click();
  await button(page, 'Hide').click();
  assert.equal(await page.getByLabel('Show carriage', {exact: true}).isChecked(), false);
  await page.getByLabel('Show carriage', {exact: true}).check();
  await button(page, 'Exploded').click();
  assert.notDeepEqual(await canvas.screenshot(), installed);
  assert.equal(await button(page, 'Top').getAttribute('aria-pressed'), 'true');
  await page.getByText('Rails', {exact: true}).click();
  assert.equal(await button(page, 'Left rail').isVisible(), false);
  await button(page, 'Installed').click();
  assert.deepEqual(await canvas.screenshot(), installed);
  await snap(page, 'Assembly');
});
