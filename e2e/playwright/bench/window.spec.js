import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'
import { execFileSync } from 'child_process'
import fs from 'fs'
import path from 'path'

// What a long entry costs to open, to scroll through and to type in. NOT part
// of the regression suite.
//
//   pnpm playwright test --config bench/playwright.bench.config.js bench/window.spec.js
//
// Needs the large fixtures (see bench/README.md). Prints one `WINDOW_BENCH` row
// per entry:
//
// * open: three fresh opens: time until the first block can be used, until the
//   main thread is idle, bytes received, and how many blocks are on the page;
// * keyFirst, keyLast: a warmed-up keystroke in the first block, and in the
//   last one after scrolling through the entry: bytes and the time the page
//   spends on what comes back;
// * scroll: the same for scrolling to the end one screen at a time: requests
//   for more blocks, their bytes and the longest answer to one;
// * memory: the LiveView process before and after the scroll, when
//   BENCH_MEMORY names a script to run (`e2e/bench/measure_lv_memory.exs`).

const IDS = JSON.parse(fs.readFileSync(path.join(__dirname, 'fixture-ids.json'), 'utf8'))
const BLOCK = '[phx-hook="Brando.Block"]:not(.ref_block)'
const PLACEHOLDER = '[data-block-placeholder]'
const CPU = Number(process.env.BENCH_CPU || 1)
const OPENS = Number(process.env.BENCH_OPENS || 3)

test.use({ viewport: { width: 1400, height: 1200 }, actionTimeout: 20000 })
test.setTimeout(600000)

const memory = () => {
  if (!process.env.BENCH_MEMORY) return null
  const out = execFileSync('mise', ['exec', '--', 'elixir', '--sname', 'measure', '--cookie', 'benchcookie', process.env.BENCH_MEMORY], { encoding: 'utf8' })
  return Number(/lv_post=([\d.]+)/.exec(out)[1])
}

for (const [label, id] of [...Object.entries(IDS.flat).map(([size, id]) => [`flat-${size}`, id]), ['nested', IDS.nested]]) {
  test(`window bench ${label}`, async ({ page }) => {
    const frames = []
    page.on('websocket', ws => {
      const keep = dir => ({ payload }) => {
        if (typeof payload === 'string' && !payload.includes('"phoenix"')) frames.push({ dir, n: Buffer.byteLength(payload), show: /"show_blocks"/.test(payload) })
      }
      ws.on('framesent', keep('out'))
      ws.on('framereceived', keep('in'))
    })
    const since = mark => {
      const slice = frames.slice(mark)
      const sum = dir => slice.filter(f => f.dir === dir).reduce((a, f) => a + f.n, 0)
      return { in: sum('in'), out: sum('out'), largest: Math.max(0, ...slice.filter(f => f.dir === 'in').map(f => f.n)), requests: slice.filter(f => f.show).length }
    }

    // The time each message from the server keeps the page busy, and the long
    // tasks, from before any script of the page runs.
    await page.addInitScript(() => {
      window.__messages = []
      window.__lastLongTaskEnd = 0
      const setter = Object.getOwnPropertyDescriptor(WebSocket.prototype, 'onmessage')
      Object.defineProperty(WebSocket.prototype, 'onmessage', {
        ...setter,
        set(handler) {
          setter.set.call(this, event => {
            const from = performance.now()
            handler.call(this, event)
            window.__messages.push(performance.now() - from)
          })
        },
      })
      new PerformanceObserver(list => list.getEntries().forEach(e => {
        window.__lastLongTaskEnd = Math.max(window.__lastLongTaskEnd, e.startTime + e.duration)
      })).observe({ type: 'longtask', buffered: true })
    })
    const busy = async () => page.evaluate(() => {
      const all = window.__messages.splice(0)
      const round = n => Math.round(n * 10) / 10
      return { total: round(all.reduce((a, n) => a + n, 0)), longest: round(Math.max(0, ...all)) }
    })
    const counts = async () => ({
      mounted: await page.locator(BLOCK).count(),
      placeholders: await page.locator(PLACEHOLDER).count(),
      nodes: await page.evaluate(() => document.getElementsByTagName('*').length),
    })

    if (CPU > 1) await (await page.context().newCDPSession(page)).send('Emulation.setCPUThrottlingRate', { rate: CPU })

    const row = { entry: label, cpu: CPU, open: [] }
    for (let i = 0; i < OPENS; i++) {
      const mark = frames.length
      const from = Date.now()
      await page.goto(`/admin/pages/update/${id}`)
      await expect(page.locator(BLOCK).first()).toBeVisible({ timeout: 120000 })
      const visible = Date.now() - from
      await syncLV(page, 120000)
      const usable = Date.now() - from
      const atOpen = await counts()
      const bytes = since(mark)
      await page.waitForFunction(() => performance.now() - window.__lastLongTaskEnd > 1000)
      const idle = await page.evaluate(() => Math.round(window.__lastLongTaskEnd))
      row.open.push({ visible, usable, idle, bytes: bytes.in, largest: bytes.largest, settled: since(mark).in, ...atOpen, after: await counts(), page: await busy() })
    }
    row.memoryOpen = memory()

    const key = async input => {
      await input.scrollIntoViewIfNeeded()
      await input.click()
      await page.waitForTimeout(800)
      await input.pressSequentially('A', { delay: 20 })
      await page.waitForTimeout(1400)
      await syncLV(page, 60000)
      await page.waitForTimeout(800)
      await busy()
      const mark = frames.length
      await input.pressSequentially('B', { delay: 20 })
      await page.waitForTimeout(700)
      await syncLV(page, 60000)
      return { ...since(mark), page: await busy() }
    }
    const texts = label === 'nested'
      ? page.locator('[data-block-uid]').getByLabel('Name', { exact: true })
      : page.locator('.header-block textarea')
    row.keyFirst = await key(texts.first())

    await page.evaluate(() => window.scrollTo(0, 0))
    await page.waitForTimeout(500)
    await busy()
    const mark = frames.length
    const from = Date.now()
    for (;;) {
      await page.mouse.wheel(0, 1000)
      await page.waitForTimeout(100)
      const end = await page.evaluate(placeholder => window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 2 &&
        ![...document.querySelectorAll(placeholder)].some(el => el.getClientRects().length), PLACEHOLDER)
      if (end) break
    }
    await syncLV(page, 60000)
    row.scroll = { ms: Date.now() - from, ...since(mark), page: await busy(), ...(await counts()) }
    row.keyLast = await key(texts.last())
    row.memoryScrolled = memory()
    console.log('WINDOW_BENCH ' + JSON.stringify(row))
  })
}
