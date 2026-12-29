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

test('one slider moves mesh and anchored note; scenes reset pose and custom section; variants swap geometry', async t => {
  const page = await open(t, 'Motion');
  const canvas = page.locator('canvas');
  const slider = page.getByRole('slider', {name: 'Travel'});
  const note = page.getByText('Mounting surface', {exact:true});
  const start = await note.boundingBox();
  const base = await pixels(canvas);
  await slider.press('ArrowRight');
  assert.equal(await slider.inputValue(), '2');
  assert.notDeepEqual(await pixels(canvas), base);
  await slider.press('End');
  assert.equal(await slider.inputValue(), '21');
  const end = await note.boundingBox();
  assert.ok(Math.abs(start.x - end.x) + Math.abs(start.y - end.y) > 12);
  await button(page, 'Section').click();
  assert.equal(await slider.inputValue(), '7.25');
  assert.equal(await button(page, 'Clip').getAttribute('aria-pressed'), 'true');
  assert.equal(await button(page, 'Carriage').getAttribute('aria-pressed'), 'true');
  await slider.press('ArrowRight');
  assert.equal(await slider.inputValue(), '8');
  await button(page, 'Section').click();
  await slider.press('ArrowLeft');
  assert.equal(await slider.inputValue(), '6');
  await button(page, 'Home').click();
  assert.equal(await slider.inputValue(), '0');
  assert.equal(await button(page, 'Clip').getAttribute('aria-pressed'), 'false');
  assert.deepEqual(await pixels(canvas), base);
  await snap(page, 'Motion');
  const variant = page.getByLabel('Design variant');
  await variant.selectOption({label: 'Tall'});
  assert.notDeepEqual(await pixels(canvas), base);
  assert.equal(await note.count(), 0);
  await variant.selectOption({index: 0});
  assert.deepEqual(await pixels(canvas), base);
});

test('a locked axis stays fixed and arrow keys reach the last step and exact endpoint', async t => {
  const page = await open(t, 'Locked');
  const offset = page.getByRole('slider', {name: 'Pivot · Offset'});
  const angle = page.getByRole('slider', {name: 'Pivot · Angle'});
  assert.ok(await offset.isDisabled());
  assert.equal(await offset.inputValue(), '4');
  await angle.press('End');
  assert.equal(await angle.getAttribute('aria-valuetext'), '10.123456789123°');
  await angle.press('ArrowLeft');
  assert.equal(await angle.inputValue(), '9');
  await angle.press('ArrowRight');
  assert.equal(await angle.getAttribute('aria-valuetext'), '10.123456789123°');
  assert.equal(await offset.inputValue(), '4');
});

test('descending samples, exact collision jumps and revocation on unrelated pose changes', async t => {
  const page = await open(t, 'Evidence');
  const evidence = page.locator('.evidence');
  const offset = page.getByRole('slider', {name: 'Pin · Offset'});
  const angle = page.getByRole('slider', {name: 'Pin · Angle'});
  const jump = button(page, 'First collision · 4 mm');
  await evidence.getByText('Sampled only', {exact: true}).waitFor();
  assert.match(await evidence.innerText(), /mm³ overlap/);
  await angle.press('ArrowRight');
  assert.match(await evidence.innerText(), /Not inspected/);
  assert.doesNotMatch(await evidence.innerText(), /Sampled only|mm³ overlap|mm gap/);
  assert.match(await evidence.innerText(), /restore the inspected pose/i);
  assert.match(await evidence.innerText(), /between samples are unverified/i);
  await jump.click();
  assert.equal(await offset.inputValue(), '4');
  assert.equal(await angle.inputValue(), '0');
  assert.equal(await jump.getAttribute('aria-pressed'), 'true');
  const collision = await pixels(page.locator('canvas'));
  await snap(page, 'Evidence');
  await jump.click();
  assert.notDeepEqual(await pixels(page.locator('canvas')), collision);
  await jump.click();
  await angle.press('ArrowRight');
  assert.equal(await jump.getAttribute('aria-pressed'), 'false');
  assert.doesNotMatch(await evidence.innerText(), /mm³ overlap|mm gap/);
  await jump.click();
  await button(page, 'Exploded').click();
  assert.match(await evidence.innerText(), /Not inspected/);
  assert.doesNotMatch(await evidence.innerText(), /mm³ overlap|mm gap/);
  assert.equal(await jump.isVisible(), false);
  await button(page, 'Installed').click();
  assert.equal(await jump.getAttribute('aria-pressed'), 'false');
  await evidence.getByText('Sampled only', {exact: true}).waitFor();
});

test('joint travel without controls checks the installed pose against range and samples', async t => {
  const page = await open(t, 'FixedEvidence');
  const report = name => page.locator('.ev-report').filter({has: page.getByRole('heading', {name})});
  const outside = await report('outside').innerText();
  assert.match(outside, /Not inspected/);
  assert.doesNotMatch(outside, /Travel verified|observed gap|Gap lower bound/);
  const between = await report('between').innerText();
  assert.match(between, /Between samples. This pose was not checked./);
  assert.match(between, /between samples are unverified/i);
  assert.doesNotMatch(between, /verified travel|Travel verified|pose passed/i);
  assert.equal(await report('between').locator('.ev-current').isVisible(), true);
});

test('pocket, failed thickness checks and material differences remain inspectable offline', async t => {
  const page = await open(t, 'Pocket');
  const panel = page.locator('.evidence');
  const text = await panel.innerText();
  assert.match(text, /insufficient floor/);
  assert.match(text, /2.5 mm/);
  assert.match(text, /6.5 mm/);
  assert.match(text, /Worst sample/);
  assert.match(text, /Failed/);
  const canvas = page.locator('canvas');
  const before = await pixels(canvas);
  const toggle = button(page, 'Show removed material').first();
  await toggle.click();
  assert.notDeepEqual(await pixels(canvas), before);
  await toggle.click();
  assert.deepEqual(await pixels(canvas), before);
});

test('ray-traced stills are separate from the active pose', async t => {
  const page = await open(t, 'Studio');
  const canvas = page.locator('canvas');
  const slider = page.getByRole('slider', {name: 'Travel'});
  await slider.press('End');
  const active = await pixels(canvas);
  await button(page, 'Studio').click();
  const still = page.getByRole('img', {name: /Installed/});
  await still.evaluate(image => image.decode());
  assert.equal(await still.evaluate(image => image.naturalWidth), 640);
  assert.equal(await slider.isVisible(), false);
  await button(page, 'Exploded').click();
  await page.getByRole('img', {name: /Exploded/}).evaluate(image => image.decode());
  await snap(page, 'Studio');
  await button(page, 'Interactive').click();
  assert.deepEqual(await pixels(canvas), active);
  assert.equal(await slider.inputValue(), '21');
});

test('without WebGL, the file still shows the embedded PNG and no motion claims', async t => {
  const page = await open(t, 'Motion', {}, ['--disable-webgl']);
  const img = page.getByRole('img');
  await img.evaluate(image => image.decode());
  assert.ok(await img.evaluate(image => image.naturalWidth > 100));
  assert.equal(await page.getByRole('slider').count(), 0);
  assert.match(await page.locator('main').innerText(), /WebGL/);
  await snap(page, 'Fallback');
});

test('a missing sample never conceals another region’s measured failure', async t => {
  const page = await open(t, 'Samples');
  const report = await page.locator('.evidence').innerText();
  assert.match(report, /line · Failed/);
  assert.match(report, /triangle · solid 1: no samples/);
  assert.match(report, /0\.2 mm/);
});

test('a single-leaf variant can be selected and camera clipping tracks displaced geometry', async t => {
  const page = await open(t, 'Variants');
  const variant = page.getByLabel('Design variant');
  await variant.selectOption({label: 'Lid'});
  const canvas = page.locator('canvas');
  const before = await pixels(canvas);
  await button(page, 'Identify').click();
  assert.equal(await button(page, 'Cover').getAttribute('aria-pressed'), 'true');
  assert.notDeepEqual(await pixels(canvas), before);
  await variant.selectOption({label: 'Assembly'});
  await button(page, 'Clip').click();
  await page.getByLabel('Clipping plane').selectOption('z');
  const position = page.getByLabel('Section position');
  assert.equal(Number(await position.getAttribute('max')), 20);
  await button(page, 'Exploded').click();
  assert.equal(Number(await position.getAttribute('max')), 46);
  await position.press('End');
  assert.equal(await position.inputValue(), '46');
});

test('fractional slider keys cross zero exactly and return to the inspected baseline', async t => {
  const page = await open(t, 'Variants');
  await page.getByLabel('Design variant').selectOption({label: 'Decimals'});
  const slider = page.getByRole('slider', {name: 'Slide'});
  for (const [key, value] of [['ArrowRight', '0.1'], ['ArrowLeft', '0'], ['ArrowLeft', '-0.1'], ['ArrowRight', '0']]) {
    await slider.press(key);
    assert.equal(await slider.inputValue(), value);
  }
});
