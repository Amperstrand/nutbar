// TollGate installer wizard — consumer-UX automation driver.
//
// Drives the real wizard UI (see build/installer-src/index.html):
//   #scan-view -> #select-view (#router-select, #password, #mode-wan/#mode-sta,
//   #sta-fields: #ssid + #wifi-pass, #lnurl, #deploy-btn) -> #deploy-view -> views.
//
// Design notes:
//   - viewport: null — page renders at the real window size, so the wizard's
//     CSS centering stays correct under the window manager (fixed viewports
//     crop when the window is tiled/resized: measured defect).
//   - The browser is sometimes killed silently by the environment during long
//     idle waits (no crash stderr, no OOM, no compositor logs). runFlow is
//     therefore retryable: an env-close error relaunches and re-drives.
//   - SSID matching tolerates whitespace/case drift in parsed ESSIDs.
import { chromium } from 'playwright';
import fs from 'fs';
import path from 'path';

const cfgPath = process.env.CONFIG
  || process.argv[2]
  || new URL('./config.json', import.meta.url).pathname;
const raw = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
const cfg = {
  wizardUrl: `http://localhost:${raw.deploy.port}`,
  routerIp: raw.router.ip,
  rootPassword: process.env.TOLLGATE_ROOT_PASSWORD || raw.credentials.password,
  expectedFingerprint: raw.credentials.trustFingerprint || '',
  wifiSsid: raw.wifi.ssid,
  wifiPsk: raw.wifi.psk,
  lightningAddress: raw.payout.lightningAddress,
  chromiumPath: raw.gui.chromium,
  slowMo: raw.gui.slowMo,
  shotsDir: raw.gui.shotsDir,
  holdFinalMs: raw.gui.holdFinalMs || 9000,
  deployTimeoutMs: raw.deploy.timeoutMs,
};
if (!fs.existsSync(cfg.shotsDir)) fs.mkdirSync(cfg.shotsDir, { recursive: true });

const log = (m) => console.log(`[${new Date().toISOString().slice(11, 19)}] ${m}`);
const envClosed = (e) => /has been closed|Target page/.test(String(e));

class BrowserDied extends Error {}

async function runFlow(attempt, resultsOut) {
  const browser = await chromium.launch({
    headless: false,
    executablePath: cfg.chromiumPath,
    slowMo: cfg.slowMo,
    dumpio: true,
    args: [
      '--ozone-platform=wayland',
      '--start-maximized',
      '--window-position=0,0',
      '--use-webgpu-adapter=opengles',
    ],
  });
  const ctx = await browser.newContext({ viewport: null });
  const page = await ctx.newPage();
  page.setDefaultTimeout(20000);

  let shotN = (attempt - 1) * 100;
  const shot = async (name) => {
    shotN += 1;
    await page.screenshot({
      path: path.join(cfg.shotsDir, `a${attempt}-${String(shotN % 100).padStart(2, '0')}-${name}.png`),
      fullPage: true,
    }).catch(() => {});
  };

  const step = async (name, fn) => {
    log(`STEP ${name}`);
    const t0 = Date.now();
    try {
      await fn();
      resultsOut.push({ step: name, ok: true, s: +((Date.now() - t0) / 1000).toFixed(1) });
      log('  ok');
    } catch (e) {
      if (envClosed(e)) throw new BrowserDied(String(e));
      resultsOut.push({ step: name, ok: false, s: +((Date.now() - t0) / 1000).toFixed(1), err: String(e).split('\n')[0].slice(0, 220) });
      log(`  FAIL: ${String(e).split('\n')[0].slice(0, 220)}`);
      await shot(`${name.replace(/\W+/g, '-')}-FAIL`);
    }
  };

  const humanType = async (sel, text) => {
    const el = page.locator(sel);
    await el.click();
    await el.pressSequentially(text, { delay: 45 + Math.random() * 55 });
  };

  await step('open-wizard', async () => {
    await page.goto(cfg.wizardUrl, { waitUntil: 'domcontentloaded', timeout: 30000 });
    await page.waitForTimeout(2500);
    await shot('wizard-home');
  });

  await step('scan', async () => {
    const routerOpt = page.locator(`#router-select option[value="${cfg.routerIp}"]`);
    const noRouters = page.getByText('No routers found', { exact: false });
    for (let a = 1; a <= 5; a += 1) {
      log(`  waiting for scan to list ${cfg.routerIp} (attempt ${a})...`);
      const t0 = Date.now();
      while (Date.now() - t0 < 75000) {
        if (await routerOpt.count() > 0) break;
        await page.waitForTimeout(10000);
      }
      if (await routerOpt.count() > 0) break;
      if (await noRouters.isVisible().catch(() => false)) {
        await page.reload({ waitUntil: 'domcontentloaded' });
        await page.waitForTimeout(3000);
      }
    }
    await routerOpt.first().waitFor({ state: 'attached', timeout: 10000 });
    await shot('router-listed');
  });

  await step('select-router', async () => {
    await page.locator('#router-select').selectOption(cfg.routerIp);
    await page.waitForTimeout(1200);
    await shot('router-selected');
  });

  await step('root-password', async () => {
    if (cfg.rootPassword) await humanType('#password', cfg.rootPassword);
    await shot('password-typed');
  });

  await step('hostkey-trust-screen', async () => {
    const trustBtn = page.locator('#trust-btn');
    const visible = await trustBtn.waitFor({ state: 'visible', timeout: 8000 })
      .then(() => true).catch(() => false);
    if (!visible) {
      log('  no trust prompt shown (already trusted)');
      return;
    }
    const body = await page.locator('body').innerText({ timeout: 5000 }).catch(() => '');
    if (cfg.expectedFingerprint && !body.includes(cfg.expectedFingerprint)) {
      await shot('FINGERPRINT-MISMATCH');
      throw new Error(`trust screen fingerprint does not match config pin (${cfg.expectedFingerprint})`);
    }
    await shot('trust-screen');
    await trustBtn.click();
    await page.waitForTimeout(1500);
  });

  await step('upstream-mode-sta', async () => {
    await page.locator('#mode-sta').click();
    await page.waitForTimeout(1500);
    await shot('mode-sta-selected');
  });

  await step('wifi-scan-select-ssid', async () => {
    const ssidSelect = page.locator('#ssid');
    const target = cfg.wifiSsid.toLowerCase();
    const matches = () => page.locator('#ssid option').filter({
      hasText: new RegExp(target.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'i'),
    });
    const t0 = Date.now();
    while (Date.now() - t0 < 150000) {
      if (await matches().count() > 0) break;
      const hint = (await page.locator('#ssid-hint').innerText().catch(() => '')) || '';
      if (/scan failed|host key|password/i.test(hint)) log(`  wifi-scan hint: ${hint.slice(0, 140)}`);
      const rescan = page.locator('#rescan-btn');
      if (await rescan.isEnabled().catch(() => false)) {
        log(`  target not in list (hint: ${hint.slice(0, 60)}) - rescanning`);
        await rescan.click();
      }
      await page.waitForTimeout(12000);
    }
    const opts = await matches().count();
    if (opts === 0) {
      const all = await page.locator('#ssid option').allInnerTexts().catch(() => []);
      log(`  SSID '${cfg.wifiSsid}' not found. Dropdown options: ${JSON.stringify(all).slice(0, 400)}`);
      throw new Error(`SSID ${cfg.wifiSsid} not in scan results (${all.length} options)`);
    }
    const val = await matches().first().getAttribute('value');
    await ssidSelect.selectOption(val);
    await shot('ssid-selected');
  });

  await step('wifi-password', async () => {
    await humanType('#wifi-pass', cfg.wifiPsk);
    await shot('wifi-psk-typed');
  });

  await step('lightning-address', async () => {
    await humanType('#lnurl', cfg.lightningAddress);
    await page.locator('#lnurl').blur();
    await page.waitForTimeout(800);
    await shot('lnurl-typed');
  });

  await step('deploy', async () => {
    const deployBtn = page.locator('#deploy-btn');
    const t0 = Date.now();
    while (!(await deployBtn.isEnabled().catch(() => false))) {
      if (Date.now() - t0 > 30000) throw new Error('deploy button never became enabled (checkReady false)');
      await page.waitForTimeout(2000);
    }
    log('  review pause for the camera...');
    await page.waitForTimeout(3500);
    await shot('pre-deploy-review');
    await deployBtn.click();

    const success = page.locator('#success-view');
    const failure = page.locator('#error-view');
    const t1 = Date.now();
    let n = 0;
    let lastLog = '';
    while (Date.now() - t1 < cfg.deployTimeoutMs) {
      if (await success.isVisible().catch(() => false)) break;
      if (await failure.isVisible().catch(() => false)) {
        const detail = await page.locator('#error-detail').innerText().catch(() => '');
        const fullLog = await page.locator('#deploy-log').innerText().catch(() => '');
        log('  deploy log at failure:\n' + fullLog.split('\n').map((l) => '    ' + l).join('\n'));
        throw new Error(`wizard error view: ${detail.slice(0, 180)}`);
      }
      const logTxt = await page.locator('#deploy-log').innerText().catch(() => '');
      if (logTxt && logTxt !== lastLog) {
        logTxt.split('\n').filter((l) => l && !lastLog.includes(l))
          .forEach((l) => log(`  [deploy] ${l.slice(0, 160)}`));
        lastLog = logTxt;
      }
      await page.waitForTimeout(12000);
      n += 1;
      log('  deploy running... (steps on screen)');
      if (n % 2 === 0) await shot('deploy-progress');
    }
    await success.waitFor({ state: 'visible', timeout: 5000 });
    await shot('deploy-success');
  });

  log('holding success screen for the camera...');
  await page.waitForTimeout(cfg.holdFinalMs);
  await shot('final');
  await browser.close();
}

async function main() {
  const results = [];
  for (let attempt = 1; attempt <= 3; attempt += 1) {
    log(`ATTEMPT ${attempt}/3`);
    try {
      await runFlow(attempt, results);
      console.log('\n=== WIZARD DRIVE SUMMARY ===');
      console.log(JSON.stringify(results.slice(-12), null, 2));
      process.exit(results.some((r) => !r.ok) ? 1 : 0);
    } catch (e) {
      if (e instanceof BrowserDied) {
        log(`  environment killed the browser (attempt ${attempt}) - relaunching in 3s`);
        await new Promise((r) => setTimeout(r, 3000));
        continue;
      }
      console.error('FATAL:', e);
      process.exit(2);
    }
  }
  console.error('FATAL: all attempts died with the environment closing the browser');
  process.exit(3);
}

main().catch((e) => { console.error('FATAL:', e); process.exit(2); });
