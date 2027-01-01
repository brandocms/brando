const { existsSync } = require('node:fs')
const { defineConfig, webkit } = require('@playwright/test')
const port = process.env.BRANDO_TIPTAP_TEST_PORT || 4488
module.exports = defineConfig({
  testDir: '../../test/javascript/tiptap', testMatch: '*.spec.js',
  outputDir: 'test-results/tiptap-components',
  timeout: 15000, fullyParallel: true, workers: 2,
  use: { baseURL: `http://127.0.0.1:${port}`, headless: true },
  // As in playwright.config.js: Safari's engine where it is installed, which it isn't in CI
  projects: [
    { name: 'chromium', use: { browserName: 'chromium' } },
    ...(existsSync(webkit.executablePath()) ? [{ name: 'webkit', testMatch: 'keep_places.spec.js', use: { browserName: 'webkit' } }] : []),
  ],
  webServer: {
    command: "bash -c 'cd .. && source .envrc && cd assets/backend && exec ./node_modules/.bin/vite --config tiptap.vite.config.js'",
    url: `http://127.0.0.1:${port}/tiptap.html`, reuseExistingServer: false, timeout: 30000,
  },
})
