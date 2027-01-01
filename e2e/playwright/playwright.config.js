// @ts-check
const { existsSync } = require('node:fs')
const { defineConfig, devices, webkit } = require('@playwright/test')

const port = process.env.BRANDO_E2E_PORT || process.env.PORT || '4444'

if (!/^\d+$/.test(port) || Number(port) < 1024 || Number(port) > 65535) {
  throw new Error(`Invalid BRANDO_E2E_PORT: ${port}`)
}

const host = process.env.BRANDO_URL_HOST || 'localhost'
const baseURL = (
  process.env.BRANDO_E2E_BASE_URL || `http://${host}:${port}`
).replace(/\/$/, '')

/**
 * @see https://playwright.dev/docs/test-configuration
 */
module.exports = defineConfig({
  /* Run your local dev server before starting the tests */
  webServer: {
    cwd: '../',
    command: 'mix phx.server',
    env: {
      ...process.env,
      MIX_ENV: 'e2e',
      PORT: port,
      BRANDO_E2E_PORT: port,
      BRANDO_URL_PORT: port,
    },
    url: `${baseURL}/admin/login`,
    stdout: 'pipe',
    stderr: 'pipe',
    wait: { stdout: /Running.*Endpoint.*at/ },
    reuseExistingServer:
      process.env.BRANDO_E2E_REUSE_SERVER === undefined
        ? !process.env.CI
        : process.env.BRANDO_E2E_REUSE_SERVER === 'true',
    // A coverage run (BRANDO_E2E_COVER=1) writes its export on shutdown,
    // which takes several seconds; don't kill the server halfway through it.
    gracefulShutdown: { signal: 'SIGTERM', timeout: process.env.BRANDO_E2E_COVER ? 60000 : 5000 },
  },
  testDir: './tests',
  // These need a server of their own started with BRANDO_E2E_MULTI_SITE=1
  // (config/e2e.exs); the suite's server is single-site
  testIgnore: process.env.BRANDO_E2E_MULTI_SITE === '1' ? [] : ['multi-site/**'],
  fullyParallel: false,
  forbidOnly: !!process.env.CI,
  timeout: 60000,
  // Finish reporters before GitHub's 30-minute job deadline kills the process.
  globalTimeout: process.env.CI ? 25 * 60 * 1000 : 0,
  // SQL sandboxes isolate rows, but application-wide PubSub and caches can still
  // leak transient state between workers. Keep every E2E run deterministic.
  workers: 1,
  retries: process.env.CI ? 2 : 1,
  // Retain per-test timings on successful CI runs as well as failures.
  reporter: [
    ...(process.env.CI
      ? [['github'], ['html'], ['json', { outputFile: 'test-results/results.json' }], ['dot']]
      : [['list']]),
    ['./test-support/timingReporter.js'],
  ],
  use: {
    trace: 'retain-on-failure',
    // A missing control should fail at the action, not consume a two-minute
    // media test deadline on every retry. Longer operations opt in explicitly.
    actionTimeout: 15000,
    navigationTimeout: 30000,
    screenshot: 'only-on-failure',
    baseURL: `${baseURL}/`,
    ignoreHTTPSErrors: true,
  },
  globalTeardown: require.resolve('./teardown'),

  projects: [
    // {
    //   name: 'chromium',
    //   use: { ...devices['Desktop Chrome'] },
    // },

    // {
    //   name: 'firefox',
    //   use: { ...devices['Desktop Firefox'] }
    // },

    /* Test against mobile viewports. */
    // {
    //   name: 'Mobile Chrome',
    //   use: { ...devices['Pixel 5'] },
    // },
    // {
    //   name: 'Mobile Safari',
    //   use: { ...devices['iPhone 12'] },
    // },

    /* Test against branded browsers. */
    // {
    //   name: 'Microsoft Edge',
    //   use: { ...devices['Desktop Edge'], channel: 'msedge' },
    // },
    {
      name: 'Google Chrome',
      use: { ...devices['Desktop Chrome'], channel: 'chromium' },
    },
    // What Safari does otherwise than the rest, where its engine is installed
    // (`pnpm exec playwright install webkit`). CI has Chromium alone.
    ...(existsSync(webkit.executablePath())
      ? [{ name: 'webkit', testMatch: 'blocks/keep-writing.spec.js', use: { ...devices['Desktop Safari'] } }]
      : []),
  ],
})
