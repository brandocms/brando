import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// A global set's unsaved value comes back from a lost connection: the open
// set is in the address, so LiveView's rejoin renders that set's stored form
// and replays it, and the form shows what the editor typed. A save then
// writes it. The set edited is the second of two, which a fresh mount does
// not open without the address.

// Resolves when the form next sends a `validate`
function watchValidates(page) {
  let waiting = []
  page.on('websocket', ws => ws.on('framesent', frame => {
    if (!String(frame.payload).includes('"event":"validate"')) return
    waiting.forEach(resolve => resolve())
    waiting = []
  }))
  return () => new Promise(resolve => waiting.push(resolve))
}

test('a global set’s typed value survives a lost connection and saves', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  await routeLiveSocket(page)

  await page.goto('/admin/globals')
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Address', exact: true })).toBeVisible()
  const tab = page.getByRole('button', { name: 'Opening hours', exact: true })
  await tab.click()
  await expect(page).toHaveURL(/\/admin\/globals\?set=opening_hours$/)
  await syncLV(page)

  const set = page.getByRole('region', { name: 'Opening hours', exact: true })
  const weekdays = set.getByLabel('Weekdays', { exact: true })
  await expect(weekdays).toHaveValue('09–17')

  const sent = nextValidate()
  await weekdays.fill('10–18')
  await sent
  // Out of the input, so the rejoin's patch is free to change it
  await weekdays.blur()
  await syncLV(page)

  await dropConnection(page)
  await restoreConnection(page)

  await expect(tab).toHaveAttribute('aria-pressed', 'true')
  await expect(weekdays).toHaveValue('10–18')

  await set.getByRole('button', { name: 'Save', exact: true }).click()
  await syncLV(page)
  // The saved set stays open
  await expect(tab).toHaveAttribute('aria-pressed', 'true')
  await expect(weekdays).toHaveValue('10–18')

  await page.reload()
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Opening hours', exact: true }).getByLabel('Weekdays', { exact: true })).toHaveValue('10–18')
})

test('two editors choose between their own and the latest saved value, including after a reconnect', async ({
  page,
  secondUserPage: other,
}) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  await routeLiveSocket(page)

  for (const editor of [page, other]) {
    await editor.goto('/admin/globals?set=opening_hours')
    await syncLV(editor)
  }

  const mine = page.getByLabel('Weekdays', { exact: true })
  const theirs = other.getByLabel('Weekdays', { exact: true })
  const save = page.getByRole('button', { name: 'Lagre', exact: true })
  const conflict = page.getByRole('group', { name: /Weekdays/ })
  const saveOther = async value => {
    await theirs.fill(value)
    await other.getByRole('button', { name: 'Save', exact: true }).click()
    await syncLV(other)
  }

  // A focused but untouched input must receive the change too.
  await mine.focus()
  await saveOther('08–16')
  await expect(mine).toHaveValue('08–16')
  const sent = nextValidate()
  await mine.fill('10–18')
  await sent
  await mine.blur()
  await syncLV(page)

  await dropConnection(page)
  await saveOther('09–16')
  await restoreConnection(page)
  await expect(conflict).toContainText('09–16')
  await expect(conflict).toContainText('10–18')
  await expect(mine).toHaveValue('10–18')
  await expect(save).toBeDisabled()
  await conflict.getByRole('button', { name: 'Behold min verdi' }).click()
  await expect(save).toBeEnabled()

  await saveOther('09–18')
  await expect(conflict).toContainText('09–18')
  await expect(save).toBeDisabled()
  await conflict.getByRole('button', { name: 'Behold min verdi' }).click()
  await save.click()
  await expect(theirs).toHaveValue('10–18')
  await page.reload()
  await syncLV(page)
  await expect(mine).toHaveValue('10–18')
})

test('a save during the input debounce still asks which value to keep', async ({ page, secondUserPage: other }) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  const received = new Promise(resolve => {
    page.on('websocket', socket => socket.on('framereceived', frame => {
      if (String(frame.payload).includes('Early hours')) resolve()
    }))
  })
  await page.clock.install()
  for (const editor of [page, other]) {
    await editor.goto('/admin/globals?set=opening_hours')
    await syncLV(editor)
  }

  // Hold this input's debounce until the other save reaches the page.
  const mine = page.getByLabel('Weekdays', { exact: true })
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  const sent = nextValidate()
  await mine.fill('Later hours')
  await other.getByLabel('Weekdays', { exact: true }).fill('Early hours')
  await other.getByRole('button', { name: 'Save', exact: true }).click()
  await received
  await page.clock.resume()
  await sent
  await expect(mine).toHaveValue('Later hours')
  await expect(page.getByRole('button', { name: 'Save', exact: true })).toBeDisabled()
  await page.getByRole('button', { name: 'Use saved value' }).click()
  await expect(mine).toHaveValue('Early hours')
  await page.getByRole('button', { name: 'Save', exact: true }).click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await expect(mine).toHaveValue('Early hours')
})

// Hold the local widget's timer until the other editor's save has patched
// the form. The title, saved alongside it, tells us the patch has landed.
async function openBanner(page, other) {
  expect((await page.request.post('/e2e/setup_fixtures/global-controls')).ok()).toBe(true)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.clock.install()
  for (const editor of [page, other]) {
    await editor.goto('/admin/globals?set=banner')
    await syncLV(editor)
  }
  await other.getByLabel('Title', { exact: true }).fill('Published')
}

async function saveDuringDebounce(page, other, input, value) {
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  await input.fill(value)
  await other.getByRole('button', { name: 'Save', exact: true }).click()
  await expect(page.getByLabel('Title', { exact: true })).toHaveValue('Published')
  await page.clock.resume()
}

test('a colour picked before another save keeps its starting value during the picker debounce', async ({
  page,
  secondUserPage: other,
}) => {
  await openBanner(page, other)
  for (const editor of [other, page]) await editor.locator('.color-hex').click()
  const picker = editor => editor.getByLabel('Type a color name or hex value')
  await picker(other).fill('#0000ff')
  await expect(other.locator('.color-hex')).toHaveText('#0000ff')
  await other.locator('.picker_done button').click()
  await syncLV(other)
  await saveDuringDebounce(page, other, picker(page), '#00ff00')

  const conflict = page.getByRole('group', { name: /Color/ })
  await expect(conflict).toContainText('#00ff00')
  await expect(conflict).toContainText('#0000ff')
  await expect(page.getByRole('button', { name: 'Lagre', exact: true })).toBeDisabled()
  await conflict.getByRole('button', { name: 'Bruk lagret verdi' }).click()
  await expect(page.locator('.color-hex')).toHaveText('#0000ff')
})

for (const changeType of [false, true]) {
  test(`a pending link keeps its whole value when another editor changes the ${changeType ? 'type' : 'URL and target'}`, async ({
    page,
    secondUserPage: other,
  }) => {
    await openBanner(page, other)
    for (const editor of [other, page]) await editor.locator('.link-preview').click()
    const mine = page.getByRole('dialog')
    const theirs = other.getByRole('dialog')
    if (changeType) {
      await theirs.getByLabel('Content', { exact: true }).check()
      await expect(theirs.locator('.link-picker-url')).toHaveCount(0)
    } else {
      await theirs.locator('.link-picker-url').getByLabel('URL', { exact: true }).fill('/new')
      await theirs.locator('.link-picker-url .switch').click()
    }
    await theirs.getByRole('button', { name: 'Done' }).click()
    await syncLV(other)

    const url = mine.locator('.link-picker-url').getByLabel('URL', { exact: true })
    const text = mine.getByLabel('Lenketekst', { exact: true })
    const target = mine.locator('.link-picker-url input[type="checkbox"]')
    await saveDuringDebounce(page, other, changeType ? url : text, changeType ? '/local' : 'Local')
    await expect(url).toHaveValue(changeType ? '/local' : '/old')
    await expect(text).toHaveValue(changeType ? 'Old' : 'Local')
    await expect(target).not.toBeChecked()
    await expect(page.locator('.global-conflict')).toContainText(changeType ? '/local' : 'Local')
    await mine.getByRole('button', { name: 'Ferdig' }).click()
    await expect(page.locator('.link-preview')).toContainText(changeType ? '/local' : 'Local')
    await page.getByRole('button', { name: 'Behold min verdi' }).click()
    await page.getByRole('button', { name: 'Lagre', exact: true }).click()
    await syncLV(page)
    await page.reload()
    await syncLV(page)
    await page.locator('.link-preview').click()
    await expect(url).toHaveValue(changeType ? '/local' : '/old')
    await expect(text).toHaveValue(changeType ? 'Old' : 'Local')
    await expect(target).not.toBeChecked()
  })
}
