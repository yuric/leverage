// GitHub's stable Latest URL excludes prereleases. Use the fixed asset
// of the beta that the release operator has explicitly approved.
export function betaDownloadURL(manifest) {
  if (manifest?.format !== 1 || !Number.isSafeInteger(manifest.revision) || manifest.revision < 1 ||
      !Number.isSafeInteger(manifest.minimum_safe_sequence) || manifest.minimum_safe_sequence < 1 ||
      !Array.isArray(manifest.builds) || typeof manifest.latest_approved !== 'string') return null;
  const ids = new Set();
  const sequences = new Set();
  const tags = new Set();
  for (const build of manifest.builds) {
    if (!build || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(build.id) ||
        ids.has(build.id) || sequences.has(build.sequence) ||
        !Number.isSafeInteger(build.sequence) || build.sequence < 1 ||
        typeof build.version !== 'string' || !build.version ||
        !['approved', 'candidate', 'withdrawn'].includes(build.status)) return null;
    if (build.tag != null) {
      if (typeof build.tag !== 'string' || build.tag.length > 80 || tags.has(build.tag) ||
          !/^v\d+\.\d+\.\d+(?:-[a-zA-Z0-9]+(?:[.-][a-zA-Z0-9]+)*)?$/.test(build.tag)) return null;
      tags.add(build.tag);
    } else if (build.status === 'approved') return null;
    ids.add(build.id);
    sequences.add(build.sequence);
  }
  const matches = manifest.builds.filter(build => build.id === manifest.latest_approved);
  if (matches.length !== 1) return null;
  const [build] = matches;
  if (build.status !== 'approved' || !Number.isSafeInteger(build.sequence) ||
      build.sequence < manifest.minimum_safe_sequence || typeof build.tag !== 'string' ||
      !/^v\d+\.\d+\.\d+-beta\.[1-9]\d*$/.test(build.tag) || !build.tag.startsWith(`v${build.version}-beta.`)) return null;
  return `https://github.com/yuric/leverage/releases/download/${build.tag}/Leverage-macOS-arm64.dmg`;
}

async function showBeta() {
  try {
    const response = await fetch('./.well-known/leverage-releases.json', {
      cache: 'no-store', redirect: 'error', credentials: 'omit'
    });
    if (!response.ok) return;
    const url = betaDownloadURL(await response.json());
    if (!url) return;
    for (const anchor of document.querySelectorAll('[data-beta-download]')) {
      anchor.href = url;
      anchor.hidden = false;
    }
    document.querySelector('[data-beta-fallback]').hidden = true;
    document.querySelector('[data-beta-details]').hidden = false;
  } catch {
    // An unavailable release catalog leaves the ordinary marketing page usable.
  }
}

if (typeof document !== 'undefined') showBeta();
