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

async function preview(browser, host, state, width, height, scripts = true) {
  const context = await browser.newContext({viewport: {width, height}, javaScriptEnabled: scripts});
  let intakeSucceeds = false;
  await context.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.pathname === '/intake') {
      return route.fulfill({status: intakeSucceeds ? 200 : 503, json: {
        sent: intakeSucceeds, channels: {sms: 'accepted', email: 'accepted'},
      }, headers: {'access-control-allow-origin': 'https://' + host}});
    }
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
    await page.goto('https://' + host);
    await page.waitForLoadState('networkidle');
    const links = page.getByRole('link', {name: 'Sign up', exact: true});
    assert.equal(await links.count(), 2);
    for (const link of await links.all()) {
      assert.equal(await link.getAttribute('href'), signup);
      const box = await link.boundingBox();
      assert.ok(box.x >= 0 && box.x + box.width <= width + 1);
    }
    const downloads = page.locator('[data-beta-download]:visible');
    assert.equal(await downloads.count(), state === 'approved' && scripts ? 2 : 0);
    const reached = new Set();
    for (let i = 0; i < 25 && reached.size < 2; i++) {
      await page.keyboard.press('Tab');
      const index = await links.evaluateAll(nodes => nodes.indexOf(document.activeElement));
      if (index >= 0) reached.add(index);
    }
    assert.equal(reached.size, 2);
    const header = page.locator('.site-header');
    const sticky = await header.evaluate(el => getComputedStyle(el).position === 'sticky');
    assert.equal(sticky, height > 480);
    if (scripts) {
      await page.locator('a[href="#handoffs"]').first().click();
      await page.waitForFunction(() => Math.abs(document.querySelector('#handoffs').getBoundingClientRect().top -
        parseFloat(getComputedStyle(document.documentElement).scrollPaddingTop) - 28) < 3);
    }
    if (state === 'offline' && scripts) {
      const form = page.locator('[data-beta-request]');
      await form.locator('input[type=email]').fill('preview@example.invalid');
      await form.getByRole('button').click();
      await page.getByText('Your request could not be sent. Please try again.').waitFor();
      intakeSucceeds = true;
      await form.getByRole('button').click();
      await page.getByText('Your request was sent.').waitFor();
    }
    assert.equal(await page.locator('[data-beta-request-unavailable]').isVisible(), !scripts);
    if (state === 'withdrawn' && width === 620) {
      await page.goto('https://' + host + '/download/mac');
      await page.getByRole('link', {name: 'Request beta access'}).click();
      await page.locator('#beta-request form:visible').waitFor();
      assert.equal(new URL(page.url()).hash, '#beta-request');
    }
    for (const name of ['help', 'privacy', 'terms']) {
      await page.goto('https://' + host + '/' + name + '.html');
      const box = await page.locator('.site-header').boundingBox();
      assert.ok(box.height <= 75, name + ' header ' + box.height);
    }
    console.log(host, state, width, height, scripts ? 'script' : 'no script', 'passed');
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
      await preview(browser, host, 'offline', 620, 900);
      await preview(browser, host, 'offline', 375, 812, false);
    }
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
