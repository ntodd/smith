const { test } = require('node:test');
const assert = require('node:assert/strict');
const { join } = require('node:path');
const { pathToFileURL } = require('node:url');
const { chromium } = require('playwright');
const { drawn, assertFits } = require('./drawn.cjs');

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

test('wide and tall models fill the canvas in every view, at every window shape', async t => {
  const page = await open(t, 'Bars', {viewport: {width: 1200, height: 420}});
  const canvas = page.locator('canvas');
  const variant = page.getByLabel('Design variant');
  for (const [i, name] of ['wide', 'tall'].entries()) {
    await variant.selectOption({index: i});
    for (const [width, height] of [[1200, 420], [700, 1100], [900, 900]]) {
      await page.setViewportSize({width, height});
      assertFits(await drawn(canvas), `${name} after resizing to ${width} × ${height}`);
      if (i ? width < height : width > height) await snap(page, `Bars-${name}`);
      for (const view of ['Isometric', 'Right', 'Top', 'Front']) {
        await button(page, view).click();
        assertFits(await drawn(canvas), `${name} ${view} ${width} × ${height}`);
      }
    }
  }
  const front = await pixels(canvas);
  await canvas.press('+');
  await canvas.press('Shift+ArrowRight');
  assert.notDeepEqual(await pixels(canvas), front);
  await button(page, 'Fit model').click();
  assert.deepEqual(await pixels(canvas), front);
});

test('layouts refit, hidden components do not count, and changes keep the zoom', async t => {
  const page = await open(t, 'Assembly', {viewport: {width: 1300, height: 600}});
  const canvas = page.locator('canvas');
  await button(page, 'Front').click();
  for (const layout of ['Exploded', 'Installed']) {
    await button(page, layout).click();
    assertFits(await drawn(canvas), layout);
  }
  const all = await drawn(canvas);
  const show = name => page.getByLabel(`Show ${name}`, {exact: true});
  for (const name of ['base', 'rails/left-rail', 'rails/right-rail']) await show(name).uncheck();
  const carriage = await drawn(canvas);
  assert.ok(carriage.width < all.width / 2, 'hiding a component must not zoom');
  await button(page, 'Fit model').click();
  const fitted = await drawn(canvas);
  assertFits(fitted, 'only the carriage');
  assert.ok(fitted.width > 1.5 * carriage.width);
  await show('carriage').uncheck();
  assert.equal(await drawn(canvas), null);
  await button(page, 'Right').click();
  await show('base').check();
  assertFits(await drawn(canvas), 'shown after fitting an empty scene');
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

test('retention shows a collision as the wanted outcome', async t => {
  const page = await open(t, 'Retention');
  const report = page.locator('.ev-report').filter({has: page.getByRole('heading', {name: 'retention'})});
  assert.match(await report.innerText(), /Blocked/);
  assert.match(await report.innerText(), /Material in the way/);
  assert.doesNotMatch(await report.innerText(), /Failed|Required gap|Travel verified|No violations/);
  // The rod meets the stop at 3 mm; samples are 0.15 mm apart from 2 mm.
  const collision = report.getByRole('button', {name: 'First collision · 3.05 mm'});
  await collision.click();
  assert.match(await report.innerText(), /0.05 mm³ overlap/);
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

test('print findings cut the installed model, track the camera and restore the previous section', async t => {
  const page = await open(t, 'Printability');
  const panel = page.locator('.evidence');
  const text = await panel.innerText();
  assert.match(text, /Profile · /);
  assert.match(text, /Only\s+<rim>/);
  assert.equal(await panel.locator('rim').count(), 0);
  assert.match(text, /\d+ samples/);
  assert.match(text, /Maximum span\s+[\d.]+ mm/);
  const bridge = panel.getByRole('button', {name: /^Section · bridge · [\d.]+ mm$/}).first();
  const wall = panel.getByRole('button', {name: /^Section · (wall thickness|feature width) · /}).first();
  const marker = page.locator('article .ev-witness');
  const dimension = marker.locator('.ev-dimension');
  const canvas = page.locator('canvas');
  await button(page, 'Clip').click();
  const plane = page.getByLabel('Clipping plane');
  await plane.selectOption('x');
  await button(page, 'Flip side').click();
  const previous = await pixels(canvas);
  await bridge.press('Enter');
  assert.equal(await bridge.getAttribute('aria-pressed'), 'true');
  assert.equal(await plane.inputValue(), 'witness');
  assert.equal(await page.getByLabel('Section position').isDisabled(), true);
  assert.notDeepEqual(await pixels(canvas), previous);
  assert.equal(await dimension.innerText(), (await bridge.innerText()).split(' · ').at(-1));
  const segment = marker.locator('.ev-span');
  const start = await segment.boundingBox();
  assert.ok(Math.hypot(start.width, start.height) > 5);
  await wall.click();
  assert.equal(await bridge.getAttribute('aria-pressed'), 'false');
  assert.equal(await dimension.innerText(), (await wall.innerText()).split(' · ').at(-1));
  await wall.click();
  assert.equal(await marker.isVisible(), false);
  assert.equal(await plane.inputValue(), 'x');
  assert.deepEqual(await pixels(canvas), previous);
  await bridge.click();
  await button(page, 'Clip').click();
  await button(page, 'Top').click();
  assert.notDeepEqual(await segment.boundingBox(), start);
  assert.ok(await dimension.isVisible());
  await snap(page, 'Printability');
  await button(page, 'Restore pose').click();
  assert.equal(await marker.isVisible(), false);
  assert.equal(await bridge.getAttribute('aria-pressed'), 'false');
  assert.equal(await button(page, 'Clip').getAttribute('aria-pressed'), 'false');
});

test('a single angle witness yields to manual clipping and never leaks into another variant', async t => {
  const page = await open(t, 'Printability', {viewport: {width: 375, height: 710}, hasTouch: true, isMobile: true});
  const angle = page.getByRole('button', {name: /^Section · overhang · [\d.]+°$/}).first();
  const marker = page.locator('article .ev-witness');
  await button(page, 'Top').tap();
  await angle.tap();
  assert.match(await marker.innerText(), /°/);
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), 375);
  await snap(page, 'Printability-mobile');
  await button(page, 'Clip').tap();
  const plane = page.getByLabel('Clipping plane');
  const details = angle.locator('..').locator('details');
  await details.locator('summary').tap();
  const point = await details.locator('.ev-field span:last-child').innerText();
  const z = parseFloat(point.split(', ').at(-1));
  const section = Number(await page.getByLabel('Section position').inputValue());
  assert.ok(Math.abs(section - z) < 1e-6 * Math.max(1, Math.abs(z)));
  await plane.selectOption('z');
  assert.equal(await angle.getAttribute('aria-pressed'), 'false');
  assert.equal(await marker.isVisible(), false);
  assert.equal(await plane.inputValue(), 'z');
  await angle.tap();
  await page.getByLabel('Design variant').selectOption({label: 'Blank'});
  assert.equal(await marker.isVisible(), false);
  assert.equal(await plane.inputValue(), 'off');
  assert.equal(await page.locator('.evidence').count(), 0);
});

test('a measured regional failure remains selectable despite incomplete coverage, but not when hidden', async t => {
  const page = await open(t, 'Samples');
  const section = button(page, 'Section · feature width · 0.2 mm');
  await section.click();
  assert.match(await page.locator('.evidence').innerText(), /triangle · solid 1: no samples/);
  assert.equal(await page.locator('.ev-dimension').innerText(), '0.2 mm');
  await page.getByLabel('Show line', {exact: true}).uncheck();
  assert.equal(await page.locator('.ev-witness').isVisible(), false);
  assert.equal(await button(page, 'Clip').getAttribute('aria-pressed'), 'false');
  assert.match(await page.locator('.evidence').innerText(), /Not inspected/);
  assert.doesNotMatch(await page.locator('.evidence').innerText(), /0\.2 mm/);
  await button(page, 'Show all').click();
  assert.equal(await section.getAttribute('aria-pressed'), 'false');
});

test('an interrupted graphics context never shows a stale measurement', async t => {
  const page = await open(t, 'Printability');
  const marker = page.locator('article .ev-witness');
  await page.getByRole('button', {name: /^Section · bridge/}).first().click();
  await marker.waitFor({state: 'visible'});
  const canvas = page.locator('canvas');
  const loss = await canvas.evaluateHandle(c => {
    const gl = c.getContext('webgl2') || c.getContext('webgl');
    return gl.getExtension('WEBGL_lose_context');
  });
  await loss.evaluate(ext => ext.loseContext());
  await marker.waitFor({state: 'hidden'});
  await page.getByRole('button', {name: /^Section · wall thickness/}).first().click();
  assert.equal(await marker.isVisible(), false);
  await loss.evaluate(ext => ext.restoreContext());
  await marker.waitFor({state: 'visible'});
  assert.match(await marker.innerText(), /1\.5 mm/);
});

test('diagnostic meshes and localized measurements are mutually exclusive', async t => {
  const page = await open(t, 'Pocket');
  const section = page.getByRole('button', {name: /^Section · wall thickness · /});
  const removed = button(page, 'Show removed material').first();
  await removed.click();
  await section.click();
  assert.equal(await removed.getAttribute('aria-pressed'), 'false');
  assert.ok(await page.locator('.ev-witness').isVisible());
  await removed.click();
  assert.equal(await section.getAttribute('aria-pressed'), 'false');
  assert.equal(await page.locator('.ev-witness').isVisible(), false);
  assert.equal(await button(page, 'Clip').getAttribute('aria-pressed'), 'false');
});

test('a checked sequence scrubs, steps and plays through every phase', async t => {
  const page = await open(t, 'Sequence');
  const panel = page.locator('.sequence');
  const timeline = page.getByRole('slider', {name: 'Sequence'});
  const lift = page.getByRole('slider', {name: 'Lift'});
  const drive = page.getByRole('slider', {name: 'Drive'});
  assert.match(await panel.innerText(), /Passed/);
  assert.match(await panel.innerText(), /Whole path checked/);
  const start = await pixels(page.locator('canvas'));

  // The end of a phase belongs to that phase, at its exact declared pose.
  await button(page, '1. Lift the bar').click();
  assert.equal(await lift.inputValue(), '6');
  assert.equal(await drive.inputValue(), '0');
  assert.match(await timeline.getAttribute('aria-valuetext'), /1\. Lift the bar, 100%/);
  assert.notDeepEqual(await pixels(page.locator('canvas')), start);
  await timeline.fill('1.5');
  assert.equal(await drive.inputValue(), '12');
  assert.match(await panel.innerText(), /2\. Drive through · 50%/);
  await snap(page, 'Sequence');

  // Moving one joint by hand leaves the checked path, and the panel says so.
  await lift.focus();
  await lift.press('Home');
  assert.match(await panel.innerText(), /Not a pose of this sequence/);
  assert.equal(await timeline.getAttribute('aria-valuetext'), 'Not a pose of this sequence');
  await button(page, 'Bar up').click();
  assert.doesNotMatch(await panel.innerText(), /Not a pose/);

  // A pose set by hand can still lie on the checked path.
  await timeline.fill('0');
  await lift.fill('3');
  assert.match(await panel.innerText(), /1\. Lift the bar · 50%/);
  assert.equal(await timeline.inputValue(), '0.5');
  // Rounding is allowed only for a joint that moves.
  await drive.fill('0.0000000005');
  assert.match(await panel.innerText(), /Not a pose of this sequence/);

  // Long decimals stay out of the row but not out of the exact value.
  await timeline.fill('1.123456');
  const shown = page.locator('.slider', {has: page.getByRole('slider', {name: 'Drive'})}).locator('output');
  assert.equal(await shown.innerText(), '2.963 mm');
  assert.match(await drive.getAttribute('aria-valuetext'), /^2\.96294(4|39+\d*|40+\d*) mm$/);
  await timeline.fill('0.0001');
  const raised = page.locator('.slider', {has: lift}).locator('output');
  assert.equal(await raised.innerText(), '0.0006 mm');
  await button(page, 'Bar up').click();
  await button(page, 'Exploded').click();
  assert.match(await panel.innerText(), /Not a pose of this sequence/);

  await button(page, 'Play').click();
  await button(page, 'Pause').waitFor();
  await page.waitForFunction(() => document.querySelector('.sequence input').valueAsNumber > 0.2);
  assert.equal(await button(page, 'Installed').getAttribute('aria-pressed'), 'true');
  await button(page, 'Pause').click();
  const paused = await timeline.inputValue();
  await page.waitForTimeout(150);
  assert.equal(await timeline.inputValue(), paused);
  await button(page, 'Play').click();
  await page.waitForFunction(() => document.querySelector('.sequence input').value === '2');
  await button(page, 'Play').waitFor();
  assert.equal(await drive.inputValue(), '24');
});

test('playback stops at a collision, shows the pair, and can go on', async t => {
  const page = await open(t, 'Sequence');
  await page.getByLabel('Design variant').selectOption({label: 'Both at once'});
  const panel = page.locator('.sequence');
  const timeline = page.getByRole('slider', {name: 'Sequence'});
  assert.match(await panel.innerText(), /Failed/);
  await button(page, 'Play').click();
  await button(page, 'Play').waitFor();
  const at = Number(await timeline.inputValue());
  assert.ok(at > 0.4 && at < 0.7, `stopped at ${at}`);
  const collision = panel.getByRole('button', {name: /^Bar and cart collide/});
  assert.equal(await collision.getAttribute('aria-pressed'), 'true');
  await snap(page, 'Collision');
  await button(page, 'Play').click();
  await page.waitForFunction(() => document.querySelector('.sequence input').value === '1');

  // Replaying from the end starts over and stops at the collision again.
  await button(page, 'Play').click();
  await button(page, 'Play').waitFor();
  assert.ok(Math.abs(Number(await timeline.inputValue()) - at) < 1e-9);

  // A frame can carry a time from before the click. It must not stop playback here again.
  await page.evaluate(() => {
    const real = window.requestAnimationFrame;
    window.requestAnimationFrame = callback => {
      window.requestAnimationFrame = real;
      return real(now => callback(now - 1000));
    };
  });
  await button(page, 'Play').click();
  await page.waitForFunction(() => document.querySelector('.sequence input').value === '1');

  // A jump lands on the reported pose.
  await collision.click();
  assert.ok(Math.abs(Number(await timeline.inputValue()) - at) < 1e-9);
  await page.getByLabel('Design variant').selectOption({index: 0});
  await page.waitForTimeout(100);
  assert.equal(await timeline.inputValue(), '0');
});

test('reduced motion steps from phase to phase', async t => {
  const page = await open(t, 'Sequence', {reducedMotion: 'reduce'});
  const seen = await page.evaluate(() => new Promise(resolve => {
    const input = document.querySelector('.sequence input'), values = [];
    document.querySelector('.sequence button').click();
    const timer = setInterval(() => {
      if (values.at(-1) !== input.value) values.push(input.value);
      if (input.value === '2') { clearInterval(timer); resolve(values); }
    }, 20);
  }));
  assert.deepEqual(seen.filter(v => v !== '0'), ['1', '2']);
});

test('time spent in a hidden tab does not skip the motion', async t => {
  const page = await open(t, 'Sequence');
  const first = await page.evaluate(() => new Promise(resolve => {
    const real = window.requestAnimationFrame;
    window.requestAnimationFrame = callback => {
      window.requestAnimationFrame = real;
      return real(now => {
        callback(now + 10000);
        resolve(document.querySelector('.sequence input').valueAsNumber);
      });
    };
    document.querySelector('.sequence button').click();
  }));
  assert.ok(first < 0.2, `one frame moved to ${first}`);
});

test('every problem at the last moment gets its own stop', async t => {
  const page = await open(t, 'Awkward');
  const panel = page.locator('.sequence');
  const timeline = page.getByRole('slider', {name: 'Sequence'});
  const misses = panel.getByRole('button', {name: /do not meet/});
  assert.equal(await misses.count(), 2);
  for (const i of [0, 1]) {
    await button(page, 'Play').click();
    await button(page, 'Play').waitFor();
    assert.equal(await timeline.inputValue(), '1');
    assert.equal(await misses.nth(i).getAttribute('aria-pressed'), 'true');
    assert.equal(await misses.nth(1 - i).getAttribute('aria-pressed'), 'false');
  }
  await button(page, 'Play').click();
  await page.waitForFunction(() => document.querySelector('.sequence input').valueAsNumber < 0.5);
});

test('reduced motion does not use up problems in a hidden tab', async t => {
  const page = await open(t, 'Awkward', {reducedMotion: 'reduce'});
  const misses = page.locator('.sequence').getByRole('button', {name: /do not meet/});
  await misses.nth(0).click();
  await page.evaluate(() => {
    Object.defineProperty(document, 'hidden', {configurable: true, get: () => true});
  });
  await button(page, 'Play').click();
  await page.waitForTimeout(1300);
  assert.equal(await misses.nth(0).getAttribute('aria-pressed'), 'true');
  await page.evaluate(() => delete document.hidden);
  await page.locator('.sequence button[aria-pressed="true"]', {hasText: 'Cart and post do not meet'}).waitFor();
});

test('exclusions and empty checks are not shown as a checked path', async t => {
  const page = await open(t, 'Awkward');
  const panel = page.locator('.sequence');
  const timeline = page.getByRole('slider', {name: 'Sequence'});
  const variant = page.getByLabel('Design variant');
  await variant.selectOption({label: 'Forced'});
  assert.match(await panel.innerText(), /Not checked: bar and cart in phase 1/);

  // The collision opens the second phase, at the pose that ended the first.
  await panel.getByRole('button', {name: /collide · 0% into phase 2/}).click();
  assert.equal(await timeline.getAttribute('aria-valuetext'), '2. Carry on, 0%');
  assert.equal(await button(page, '1. Force it').getAttribute('aria-pressed'), 'false');
  await snap(page, 'Forced');

  await variant.selectOption({label: 'Idle'});
  assert.match(await panel.innerText(), /Undecided · Nothing was checked/);
  assert.equal(await button(page, '1. Wait').getAttribute('class'), 'seq-unchecked');
});

// The boxes of everything red and everything navy on the canvas, one per run of columns.
const painted = canvas => canvas.evaluate(async c => {
  for (let i = 0; i < 2; i++) await new Promise(requestAnimationFrame);
  const copy = Object.assign(document.createElement('canvas'), {width: c.width, height: c.height});
  const ctx = copy.getContext('2d');
  ctx.drawImage(c, 0, 0);
  const {data, width, height} = ctx.getImageData(0, 0, c.width, c.height);
  const is = {red: (r, g, b) => r > 3 * g && r > 3 * b, navy: (r, g, b) => b > 3 * r && b > g};
  return Object.fromEntries(Object.entries(is).map(([name, matches]) => {
    const boxes = [];
    for (let x = 0; x < width; x++) {
      let top = height, bottom = -1;
      for (let y = 0; y < height; y++) {
        const i = 4 * (y * width + x);
        if (matches(data[i], data[i+1], data[i+2])) { top = Math.min(top, y); bottom = y + 1; }
      }
      if (bottom < 0) continue;
      const last = boxes.at(-1);
      if (last?.right === x) Object.assign(last, {right: x + 1, top: Math.min(last.top, top), bottom: Math.max(last.bottom, bottom)});
      else boxes.push({left: x, right: x + 1, top, bottom});
    }
    return [name, boxes];
  }));
});

test('a material part keeps its colors together through controls, layouts and selection', async t => {
  const page = await open(t, 'Tiles');
  const canvas = page.locator('canvas');
  const near = (a, b, label) => assert.ok(Math.abs(a - b) <= 2, `${label}: ${a} and ${b}`);
  // The red cap covers the navy base exactly and is half as thick.
  async function tiles(label) {
    const {red, navy} = await painted(canvas);
    assert.equal(red.length, 2, label);
    assert.equal(navy.length, 2, label);
    for (const [i, cap] of red.entries()) {
      near(cap.left, navy[i].left, label);
      near(cap.right, navy[i].right, label);
      near(cap.bottom, navy[i].top, label);
      near(2 * (cap.bottom - cap.top), navy[i].bottom - navy[i].top, label);
    }
    return red;
  }

  const list = page.getByRole('list', {name: 'Materials of second'});
  assert.deepEqual(await list.getByRole('listitem').allInnerTexts().then(all => all.map(s => s.split(/\s*\n\s*/))),
    [['base', 'navy'], ['cap <b>', 'red']]);

  await button(page, 'Front').click();
  const [first, second] = await tiles('installed');
  near((first.right - first.left) * 0.8, second.right - second.left, 'the second tile is turned');
  const mm = (first.right - first.left) / 10;
  await page.getByRole('slider', {name: 'Travel'}).press('End');
  const moved = await tiles('moved');
  near(moved[0].left - first.left, 20 * mm, 'travel');
  near(moved[1].left, second.left, 'the other tile stays');
  await button(page, 'Exploded').click();
  const [low, high] = await tiles('exploded');
  assert.ok(high.bottom < low.top);
  await snap(page, 'Tiles');

  // A click takes the whole tile, and hiding it takes both colors.
  await button(page, 'Installed').click();
  await button(page, 'Second').click();
  await button(page, 'Hide').click();
  const left = await painted(canvas);
  assert.equal(left.red.length, 1);
  assert.equal(left.navy.length, 1);
  assert.equal(await page.locator('.component').count(), 3);
});
