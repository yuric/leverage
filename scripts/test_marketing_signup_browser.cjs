// Run with node scripts/test_marketing_signup_browser.cjs /path/to/playwright.
// All network requests are intercepted. The page runs its production modules.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {execFileSync} = require('node:child_process');
const {chromium} = require(process.argv[2] || 'playwright');
const root = path.resolve(__dirname, '..');
const site = path.join(root, 'marketing-page');
const catalogs = path.join(__dirname, 'fixtures', 'release-withdrawal');
const signup = 'https://accounts.ageoflever.com/signup';
const availability = execFileSync('python3', ['-I', '-c',
  'import runpy, sys; sys.stdout.buffer.write(runpy.run_path(sys.argv[1])["EMPTY"])',
  path.join(__dirname, 'mac_release_channel.py')]);

async function preview(browser, host, state, width, height, scripts = true, fontSize) {
  const context = await browser.newContext({viewport: {width, height}, javaScriptEnabled: scripts, reducedMotion: 'reduce'});
  await context.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.hostname !== host) return route.abort();
    if (url.pathname === '/download/mac' && state === 'withdrawn') {
      return route.fulfill({contentType: 'text/html', body: availability});
    }
    if (url.pathname === '/.well-known/leverage-releases.json') {
      if (state === 'offline') return route.abort();
      const file = state === 'approved' ? '02-first-approved.json' : '03-first-withdrawn.json';
      return route.fulfill({path: path.join(catalogs, file), contentType: 'application/json'});
    }
    const file = path.join(site, url.pathname === '/' ? 'index.html' : url.pathname);
    if (!fs.existsSync(file) || !fs.statSync(file).isFile()) return route.fulfill({status: 404});
    return route.fulfill({path: file, contentType: file.endsWith('.mjs') ? 'text/javascript' : undefined});
  });
  try {
    const page = await context.newPage();
    if (fontSize) {
      const session = await context.newCDPSession(page);
      await session.send('Page.setFontSizes', {fontSizes: {standard: fontSize}});
    }
    await page.goto('https://' + host);
    await page.waitForLoadState('networkidle');
    if (fontSize) {
      assert.equal(await page.locator('html').evaluate(el => parseFloat(getComputedStyle(el).fontSize)), fontSize);
    }
    const links = page.getByRole('link', {name: 'Sign up', exact: true});
    assert.equal(await links.count(), 2);
    for (const link of await links.all()) {
      assert.equal(await link.getAttribute('href'), signup);
      const box = await link.boundingBox();
      assert.ok(box.x >= 0 && box.x + box.width <= width + 1);
    }
    const downloads = page.locator('[data-beta-download]:visible');
    assert.equal(await downloads.count(), state === 'approved' && scripts ? 2 : 0);
    const header = page.locator('.site-header');
    assert.equal(await header.getByRole('link', {name: 'Age of Lever', exact: true}).count(), 1);
    const expectedFocus = state === 'approved' && scripts ? 3 : 2;
    const reached = new Set();
    for (let i = 0; i < 25 && reached.size < expectedFocus; i++) {
      await page.keyboard.press('Tab');
      const index = await links.evaluateAll(nodes => nodes.indexOf(document.activeElement));
      const headerDownload = await header.locator('[data-beta-download]').evaluate(el => el === document.activeElement);
      if (index >= 0 || headerDownload) {
        const focus = await page.locator(':focus').evaluate(el => ({
          visible: el.matches(':focus-visible'),
          outline: getComputedStyle(el).outlineStyle,
          width: parseFloat(getComputedStyle(el).outlineWidth),
        }));
        assert.ok(focus.visible && focus.outline !== 'none' && focus.width > 0, 'keyboard focus is visible');
        reached.add(headerDownload ? 'download' : index);
      }
    }
    assert.equal(reached.size, expectedFocus);
    const sticky = await header.evaluate(el => getComputedStyle(el).position === 'sticky');
    assert.ok(sticky, 'the header stays sticky at increased zoom and in landscape');
    await page.locator('a[href="#handoffs"]').first().click();
    await page.waitForURL(url => url.hash === '#handoffs');
    const aligned = await page.locator('#handoffs').evaluate(el => {
      const padding = parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop);
      const margin = parseFloat(getComputedStyle(el).scrollMarginTop);
      return Math.abs(el.getBoundingClientRect().top - padding - margin) < 3;
    });
    assert.ok(aligned, 'the browser honors the anchor offset');
    const target = await page.locator('#handoffs').boundingBox();
    const pinned = await header.boundingBox();
    assert.ok(target.y >= pinned.y + pinned.height, 'the anchor clears the rendered sticky header');
    await page.locator('#handoffs').scrollIntoViewIfNeeded();
    const bounds = await header.boundingBox();
    assert.ok(Math.abs(bounds.y) < 1 && bounds.height < height / 2, 'the sticky header leaves the content visible');
    const headerLinks = [];
    for (const link of await header.getByRole('link').all()) {
      const box = await link.boundingBox();
      assert.ok(box.x >= 0 && box.x + box.width <= width + 1);
      assert.ok(box.y >= 0 && box.y + box.height <= bounds.height + 1);
      assert.ok(headerLinks.every(previous => box.x + box.width <= previous.x + 1 ||
        previous.x + previous.width <= box.x + 1 || box.y + box.height <= previous.y + 1 ||
        previous.y + previous.height <= box.y + 1), 'header links do not overlap');
      headerLinks.push(box);
    }
    assert.equal(await page.locator('#beta-request, [data-beta-request]').count(), 0);
    const footerBlocks = [];
    for (const selector of ['.site-footer .wordmark', '.site-footer .footer-links', '.site-footer .footer-notes p']) {
      for (const el of await page.locator(selector).all()) {
        const box = await el.boundingBox();
        assert.ok(box && box.x >= 0 && box.x + box.width <= width + 1, `footer element fits width: ${selector}`);
        assert.ok(footerBlocks.every(previous => box.x + box.width <= previous.x + 1 ||
          previous.x + previous.width <= box.x + 1 || box.y + box.height <= previous.y + 1 ||
          previous.y + previous.height <= box.y + 1), 'footer blocks do not overlap');
        footerBlocks.push(box);
      }
    }
    if (state === 'withdrawn' && width === 620) {
      await page.goto('https://' + host + '/download/mac');
      await page.getByRole('heading', {name: 'Leverage for Mac', exact: true}).waitFor();
      await page.getByText('A verified installer is currently unavailable.').waitFor();
      assert.equal(await page.locator('a[href*="beta-request"]').count(), 0);
      assert.equal(await page.getByRole('link', {name: /request beta access/i}).count(), 0);
      assert.equal(await page.getByRole('link', {name: 'Installation help', exact: true}).getAttribute('href'), '/help.html');
      await page.getByRole('link', {name: 'Age of Lever', exact: true}).click();
      await page.waitForURL('https://' + host + '/');
    }
    for (const name of ['help', 'privacy', 'terms']) {
      await page.goto('https://' + host + '/' + name + '.html');
      const box = await page.locator('.site-header').boundingBox();
      const maximumHeight = 4.5 * (fontSize || 16) + 3;
      assert.ok(box.height <= maximumHeight, name + ' header ' + box.height);
    }
    console.log(host, state, width, height, fontSize || 16, scripts ? 'script' : 'no script', 'passed');
  } finally { await context.close(); }
}

(async () => {
  const browser = await chromium.launch({channel: 'chrome', headless: true});
  try {
    for (const host of ['ageoflever.com', 'www.ageoflever.com']) {
      for (const state of ['approved', 'withdrawn']) {
        for (const [width, height] of [[1280, 900], [744, 900], [620, 900], [375, 812], [568, 320], [320, 256]]) {
          await preview(browser, host, state, width, height);
        }
      }
      await preview(browser, host, 'approved', 640, 360, true, 20);
      for (const fontSize of [20, 24]) {
        await preview(browser, host, 'approved', 320, 256, true, fontSize);
        await preview(browser, host, 'withdrawn', 320, 256, true, fontSize);
      }
      await preview(browser, host, 'offline', 320, 256, true, 20);
      await preview(browser, host, 'offline', 320, 256, false, 20);
      await preview(browser, host, 'offline', 620, 900);
      await preview(browser, host, 'offline', 375, 812, false);
    }
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
