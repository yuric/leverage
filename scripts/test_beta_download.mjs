import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { betaDownloadURL } from '../marketing-page/beta-download.mjs';

const build = { id: '57c71b80-eaf2-42a4-a7bc-881bfde45390', version: '0.1.0', sequence: 3, status: 'approved', tag: 'v0.1.0-beta.1' };
const catalog = { format: 1, revision: 4, minimum_safe_sequence: 3, latest_approved: build.id, builds: [build] };

test('both beta placements start hidden and use the permanent Mac download address', () => {
  const html = readFileSync(new URL('../marketing-page/index.html', import.meta.url), 'utf8');
  assert.equal((html.match(/data-beta-download hidden/g) || []).length, 2);
  assert.doesNotMatch(html, /href="[^"]*accounts\.ageoflever\.com\/signup/);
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
