import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { betaDownloadURL } from '../marketing-page/beta-download.mjs';

const build = { id: '57c71b80-eaf2-42a4-a7bc-881bfde45390', version: '0.1.0', sequence: 3, status: 'approved', tag: 'v0.1.0-beta.1' };
const catalog = { format: 1, revision: 4, minimum_safe_sequence: 3, latest_approved: build.id, builds: [build] };

test('signup is public and independent of the release-gated Mac downloads', () => {
  const html = readFileSync(new URL('../marketing-page/index.html', import.meta.url), 'utf8');
  assert.equal((html.match(/data-beta-download hidden/g) || []).length, 2);
  const header = html.match(/<header\b[\s\S]*?<\/header>/)?.[0] || '';
  const main = html.match(/<main\b[\s\S]*?<\/main>/)?.[0] || '';
  for (const [name, region] of [['header', header], ['main', main]]) {
    const links = [...region.matchAll(/<a\b[^>]*href="https:\/\/accounts\.ageoflever\.com\/signup"[^>]*>\s*Sign up\s*<\/a>/g)];
    assert.equal(links.length, 1, `${name} has exactly one hosted signup link`);
    assert.doesNotMatch(links[0][0], /\bhidden\b|\bdata-beta-[\w-]+/i);
  }
  assert.doesNotMatch(html, /accounts\.ageoflever\.com(?!\/signup")/);
  assert.equal((html.match(/\bid="beta-request"/g) || []).length, 1);
  const target = html.match(/<section\b[^>]*id="beta-request"[^>]*>[\s\S]*?<\/section>/)?.[0];
  assert.ok(target);
  assert.doesNotMatch(target.split('>')[0], /\bhidden\b|data-beta-(?:details|fallback)/);
  assert.match(target, /<form\b[^>]*data-beta-request[^>]*hidden/);
  const styles = readFileSync(new URL('../marketing-page/styles.css', import.meta.url), 'utf8');
  assert.match(styles, /:root\s*\{[^}]*scroll-padding-top: var\(--header-height\)/);
  assert.match(styles, /\[id\]\s*\{\s*scroll-margin-top: 1\.75rem/);
  assert.doesNotMatch(html, /<a\b[^>]*>\s*(?:Sign in|Log in|Sign-in)\s*<\/a>/i);
  assert.equal(betaDownloadURL(catalog), 'https://ageoflever.com/download/mac');
});

test('missing, withdrawn, candidate and invalid destinations keep downloads closed', () => {
  for (const item of [null, {}, {...catalog, latest_approved: null}, {...catalog, builds: [build, build]},
    {...catalog, minimum_safe_sequence: 4}, ...[
      {status: 'withdrawn'}, {status: 'candidate'}, {tag: '../other'}, {version: '0.2.0'}, {id: 'invalid'},
      {tag: 'https://example.test'}, {tag: 'v0.1.0-beta.1/another-file'}, {sequence: null}
    ].map(change => ({...catalog, builds: [{...build, ...change}]}))]) {
    assert.equal(betaDownloadURL(item), null);
  }
});

test('already-open download links survive a promotion, rollback or switch to stable', () => {
  const newer = {...build, id: 'fa89b234-932f-49ca-a837-d7e776031987', sequence: 4,
    tag: 'v0.2.0', version: '0.2.0'};
  const updated = {...catalog, revision: 5, latest_approved: newer.id, builds: [build, newer]};
  assert.equal(betaDownloadURL(updated), betaDownloadURL(catalog));
  assert.equal(betaDownloadURL({...updated, latest_approved: build.id}), betaDownloadURL(updated));
});

test('an in-flight switch preserves the selected download until the first approval', () => {
  const pending = {...catalog, pending_download: {action: 'promote', build_id: build.id},
    builds: [{...build, sha256: 'a'.repeat(64)}]};
  assert.equal(betaDownloadURL({...pending, latest_approved: null}), null);
  assert.equal(betaDownloadURL(pending), 'https://ageoflever.com/download/mac');
});

test('the withdrawal drill opens and closes both download buttons with the release channel', () => {
  // The catalogs are what scripts/test_mac_release_channel.py publishes in its drill.
  const drill = new URL('./fixtures/release-withdrawal/', import.meta.url);
  const { steps } = JSON.parse(readFileSync(new URL('drill.json', drill), 'utf8'));
  assert.equal(steps.length, 8);
  for (const step of steps) {
    const published = JSON.parse(readFileSync(new URL(step.catalog, drill), 'utf8'));
    const expected = step.download === null ? null : 'https://ageoflever.com/download/mac';
    assert.equal(betaDownloadURL(published), expected, step.catalog);
  }
  const rolledBack = JSON.parse(readFileSync(new URL(steps.at(-1).catalog, drill), 'utf8'));
  for (const build of rolledBack.builds.filter(build => build.status === 'withdrawn')) {
    assert.equal(betaDownloadURL({...rolledBack, latest_approved: build.id}), null);
  }
});
