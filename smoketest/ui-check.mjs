// Console UI smoke check.
//
// Headless-browser check inspired by streamshub/systemtests' Playwright
// utils, stripped down to the essentials:
//   1. Open the Console topics page for the smoke Kafka cluster
//   2. If a login modal appears (security enabled), log in with the
//      KafkaUser credentials passed as arguments
//   3. Assert the smoke topic is listed
//   4. Take a screenshot on both success and failure
//
// Usage:
//   node ui-check.mjs \
//     --url http://smoke-console.127.0.0.1.nip.io \
//     --kafka smoke-kafka --topic smoke-topic \
//     [--username smoke-kafka-user --password <secret>] \
//     --out smoketest/artifacts
import { chromium } from 'playwright';
import { mkdirSync } from 'node:fs';
import { resolve } from 'node:path';

function arg(name, fallback = '') {
  const i = process.argv.indexOf(`--${name}`);
  return i > -1 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
}

const url = arg('url');
const kafkaName = arg('kafka');
const topicName = arg('topic');
const username = arg('username');
const password = arg('password');
const outDir = resolve(arg('out', 'artifacts'));

if (!url || !kafkaName || !topicName) {
  console.error('usage: ui-check.mjs --url URL --kafka NAME --topic NAME [--username U --password P] [--out DIR]');
  process.exit(2);
}
if (!username !== !password) {
  console.error('--username and --password must be passed together (or neither)');
  process.exit(2);
}
mkdirSync(outDir, { recursive: true });

const topicsUrl = `${url.replace(/\/$/, '')}/kafka/${kafkaName}/topics`;
const screenshot = (page, name) => page.screenshot({ path: `${outDir}/${name}.png`, fullPage: true });

const browser = await chromium.launch({ headless: true });
const context = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1280, height: 900 } });
const page = await context.newPage();
page.setDefaultTimeout(30_000);

try {
  // The console API can still be warming up right after the CR goes Ready.
  let loaded = false;
  for (let attempt = 1; attempt <= 5; attempt++) {
    try {
      console.log(`Navigating to ${topicsUrl} (attempt ${attempt})...`);
      await page.goto(topicsUrl, { waitUntil: 'load', timeout: 30_000 });
      loaded = true;
      break;
    } catch (e) {
      console.log(`Navigation failed: ${e.message.split('\n')[0]}`);
      await page.waitForTimeout(5_000);
    }
  }
  if (!loaded) throw new Error(`Could not load ${topicsUrl} after 5 attempts`);
  await screenshot(page, '01-topics-initial');

  // Login modal appears only when the console demands auth; with no
  // `security` configured this is skipped entirely.
  const dialog = page.getByRole('dialog');
  if (await dialog.isVisible().catch(() => false)) {
    if (!username) throw new Error('Login dialog appeared but no credentials were passed');
    console.log('Login dialog detected, logging in...');
    await dialog.locator('form input#username').fill(username);
    await dialog.locator('form input#password').fill(password);
    await dialog.getByRole('button', { name: 'Login' }).click();
    await page.waitForTimeout(5_000);
    await screenshot(page, '02-after-login');
  }

  // Topics list is served from the Kafka admin client — this proves the
  // whole chain: UI -> console API -> Kafka over the tls listener.
  console.log(`Waiting for topic "${topicName}" to appear on the topics page...`);
  let found = false;
  for (let attempt = 1; attempt <= 6; attempt++) {
    if (await page.getByText(topicName, { exact: true }).isVisible().catch(() => false)) {
      found = true;
      break;
    }
    console.log(`Topic not visible yet (attempt ${attempt}/6), reloading...`);
    await page.reload({ waitUntil: 'load' });
    await page.waitForTimeout(10_000);
  }
  if (!found) throw new Error(`Topic "${topicName}" did not appear on ${topicsUrl}`);
  await screenshot(page, '03-topics-success');

  console.log('UI check PASSED: console UI is serving and connected to Kafka.');
  await browser.close();
} catch (e) {
  await screenshot(page, '99-failure').catch(() => {});
  console.error(`UI check FAILED: ${e.message}`);
  await browser.close();
  process.exit(1);
}
