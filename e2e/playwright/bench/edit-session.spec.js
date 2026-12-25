import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'
import fs from 'fs'
import path from 'path'

// Edit session benchmark (#2992). NOT part of the regression suite.
//
//   cd e2e && source .envrc && cd playwright
//   pnpm playwright test --config bench/playwright.bench.config.js bench/edit-session.spec.js
//
// Needs the large fixtures (see bench/README.md). Prints `ES_BENCH` rows:
//
// * open: time from navigation until the first block is visible and the
//   LiveView is idle, three fresh opens per entry;
// * typing: bytes in and out for one warmed-up keystroke on the typist;
// * observer: bytes a second editor on the same entry receives for that
//   keystroke, and for the blur that follows it;
// * window: the keystroke's start and end (ms since the epoch), to match
//   server-side LiveView telemetry against.

const IDS = JSON.parse(fs.readFileSync(path.join(__dirname, 'fixture-ids.json'), 'utf8'))

test.use({ viewport: { width: 1400, height: 1200 }, actionTimeout: 20000 })

const recorder = page => {
  const frames = []
  page.on('websocket', ws => {
    ws.on('framesent', d => typeof d.payload === 'string' && frames.push({ dir: 'out', n: Buffer.byteLength(d.payload), p: d.payload }))
    ws.on('framereceived', d => typeof d.payload === 'string' && frames.push({ dir: 'in', n: Buffer.byteLength(d.payload), p: d.payload }))
  })

  const mark = () => frames.length
  const since = m => {
    const slice = frames.slice(m).filter(f => !f.p.includes('"phoenix"'))
    const sum = dir => slice.filter(f => f.dir === dir).reduce((a, f) => a + f.n, 0)
    const large = slice.filter(f => f.n > 50000).map(f => {
      const payload = JSON.parse(f.p)[4]
      return { bytes: f.n, event: payload.event, dir: f.dir }
    })
    return { out: sum('out'), in: sum('in'), frames: slice.length, large }
  }
  return { mark, since }
}

const open = async (page, id) => {
  const t0 = Date.now()
  await page.goto(`/admin/pages/update/${id}`)
  await syncLV(page, 120000)
  await expect(page.locator('[data-block-uid]').first()).toBeVisible({ timeout: 120000 })
  await syncLV(page, 120000)
  return Date.now() - t0
}

const enabled = process.env.BRANDO_BENCH_TEXT === 'on'

async function setFlag(page, on) {
  const response = await page.request.post('/e2e/collaborative-text/' + (on ? 'on' : 'off'))
  expect(response.ok()).toBeTruthy()
}

test.beforeEach(async ({ page }) => setFlag(page, enabled))
test.afterEach(async ({ page }) => setFlag(page, false))

for (const [label, id] of [['flat-115', IDS.flat['115']], ['nested', IDS.nested]]) {
  test(`edit session bench ${label}`, async ({ page, secondUserPage }) => {
    test.setTimeout(600000)
    const row = { entry: label, enabled, open: [], fields: [] }
    const typist = recorder(page)
    const observer = recorder(secondUserPage)
    for (let i = 0; i < 3; i++) row.open.push(await open(page, id))

    await open(secondUserPage, id)
    await page.waitForTimeout(1500)

    // Sample a quiet window after warming each field, excluding lazy bind,
    // initial focus and the subsequent blur from both sides' byte counts.
    const title = page.getByLabel('Title', { exact: true })
    const block = label === 'nested'
      ? page.locator('[data-block-uid]').getByLabel('Name', { exact: true }).first()
      : page.locator('.header-block textarea').first()
    for (const input of [title, block]) {
      await input.click()
      await page.waitForTimeout(800)
      await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(enabled)
      const field = await input.evaluate(el => ({ name: el.name, form: el.form.id }))
      await input.pressSequentially('A', { delay: 20 })
      await page.waitForTimeout(1400)
      await syncLV(page, 60000)
      await page.waitForTimeout(800)

      const t = typist.mark()
      const o = observer.mark()
      const from = Date.now()
      await input.pressSequentially('B', { delay: 20 })
      await page.waitForTimeout(1400)
      await syncLV(page, 60000)
      await page.waitForTimeout(600)
      field.typing = typist.since(t)
      field.window = [from, Date.now()]
      field.observerKeystroke = observer.since(o)
      const blur = observer.mark()
      await input.blur()
      await page.waitForTimeout(1500)
      field.observerBlur = observer.since(blur)
      row.fields.push(field)
    }

    const memory = await page.request.post('/e2e/collaborative-text/memory', { data: { id } })
    expect(memory.ok(), await memory.text()).toBeTruthy()
    row.memory = await memory.json()
    console.log('ES_BENCH ' + JSON.stringify(row))
  })
}
