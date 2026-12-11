// Console page screenshots.
//
// Captures a full-page screenshot of each main Console page, used by the
// post-release workflow to attach a "how this version looked" image set to
// the chart release (console-operator-X.Y.Z).
//
// Each page is best-effort: if one page fails to render (renamed route in
// a future version, transient error), a warning is printed and the rest
// are still captured. The script only fails when NO page could be captured.
//
// Usage:
//   node screenshot.mjs --url https://console.example.com \
//     --kafka smoke-kafka --out smoketest/artifacts
import { chromium } from 'playwright';
import { mkdirSync, statSync } from 'node:fs';
import { resolve } from 'node:path';

function arg(name, fallback = '') {
  const i = process.argv.indexOf(`--${name}`);
  return i > -1 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
}

const url = arg('url');
const kafkaName = arg('kafka');
const outDir = resolve(arg('out', 'artifacts'));

if (!url || !kafkaName) {
  console.error('usage: screenshot.mjs --url URL --kafka NAME [--out DIR]');
  process.exit(2);
}
mkdirSync(outDir, { recursive: true });

const base = url.replace(/\/$/, '');
const pages = [
  { file: 'console-overview.png', subpath: 'overview' },
  { file: 'console-topics.png', subpath: 'topics' },
  { file: 'console-users.png', subpath: 'users' },
  { file: 'console-nodes.png', subpath: 'nodes' },
  { file: 'console-groups.png', subpath: 'groups' },
];

const browser = await chromium.launch({ headless: true });
const context = await browser.newContext({
  ignoreHTTPSErrors: true,
  viewport: { width: 1440, height: 1000 },
});
const page = await context.newPage();
page.setDefaultTimeout(30_000);

// Same warm-up tolerance as ui-check.mjs — the console API can still be
// settling right after the Console CR goes Ready. The cluster name is
// present in the masthead on every page, so it works as a universal
// "page rendered" signal.
async function openUntilRendered(targetUrl) {
  let loaded = false;
  for (let attempt = 1; attempt <= 4; attempt++) {
    try {
      console.log(`Navigating to ${targetUrl} (attempt ${attempt})...`);
      await page.goto(targetUrl, { waitUntil: 'load', timeout: 30_000 });
      loaded = true;
      break;
    } catch (e) {
      console.log(`Navigation failed: ${e.message.split('\n')[0]}`);
      await page.waitForTimeout(10_000);
    }
  }
  if (!loaded) throw new Error('could not load page');

  for (let attempt = 1; attempt <= 6; attempt++) {
    if (await page.getByText(kafkaName, { exact: false }).first().isVisible().catch(() => false)) {
      return true;
    }
    console.log(`Page not rendered yet (attempt ${attempt}/6), reloading...`);
    await page.reload({ waitUntil: 'load' });
    await page.waitForTimeout(10_000);
  }
  throw new Error(`page never showed cluster "${kafkaName}"`);
}

const captured = [];
const failures = [];
for (const { file, subpath } of pages) {
  const targetUrl = `${base}/kafka/${kafkaName}/${subpath}`;
  try {
    await openUntilRendered(targetUrl);
    // Let async tiles and charts finish before capturing.
    await page.waitForTimeout(5_000);
    await page.screenshot({ path: `${outDir}/${file}`, fullPage: true });
    const size = statSync(`${outDir}/${file}`).size;
    console.log(`Screenshot saved: ${outDir}/${file} (${Math.round(size / 1024)} KiB)`);
    captured.push(file);
  } catch (e) {
    failures.push(`${file}: ${e.message}`);
    console.warn(`WARNING: failed to capture ${file}: ${e.message}`);
  }
}

await browser.close();

if (captured.length === 0) {
  console.error(`Screenshot FAILED — none of the pages could be captured:\n${failures.join('\n')}`);
  process.exit(1);
}
if (failures.length > 0) {
  console.warn(`Completed with warnings — captured ${captured.length}/${pages.length} pages.`);
}
console.log(`Captured ${captured.length}/${pages.length} pages.`);
