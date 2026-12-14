import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// A global set's unsaved value comes back from a lost connection: the open
// set is in the address, so LiveView's rejoin renders that set's stored form
// and replays it, and the form shows what the editor typed. A save then
// writes it. The set edited is the second of two, which a fresh mount does
// not open without the address.

// Resolves when the form next sends a `validate`
function watchValidates(page, onValidate) {
  let waiting = []
  page.on('websocket', ws => ws.on('framesent', frame => {
    if (!String(frame.payload).includes('"event":"validate"')) return
    onValidate?.()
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

async function openBanner(page, ...others) {
  expect((await page.request.post('/e2e/setup_fixtures/global-controls')).ok()).toBe(true)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.clock.install()
  for (const editor of [page, ...others]) {
    await editor.goto('/admin/globals?set=banner')
    await syncLV(editor)
  }
}

async function pickColor(editor, color) {
  await editor.locator('.color-hex').click()
  await editor.getByLabel('Type a color name or hex value').fill(color)
  await expect(editor.locator('.color-hex')).toHaveText(color)
  await editor.locator('.picker_done button').click()
  await syncLV(editor)
}

// Hold the local widget's timer until the other editor's save has patched
// the form. The title, saved alongside it, tells us the patch has landed.
async function saveDuringDebounce(page, other, edit) {
  await other.getByLabel('Title', { exact: true }).fill('Published')
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  const value = await edit()
  await other.getByRole('button', { name: 'Save', exact: true }).click()
  await expect(page.getByLabel('Title', { exact: true })).toHaveValue('Published')
  return value
}

test('a colour picked before another save keeps its starting value during the picker debounce', async ({
  page,
  secondUserPage: other,
}) => {
  let validations = 0
  watchValidates(page, () => validations++)
  await openBanner(page, other)
  await pickColor(other, '#0000ff')
  await page.locator('.color-hex').click()
  const picked = await saveDuringDebounce(page, other, async () => {
    // Typing into the picker's text box also fires the form's phx-change.
    // A slider pick reaches the form only once the picker's own timer fires.
    await page.locator('.picker_hue').click()
    const color = await page.locator('.color-hex').textContent()
    expect(color).not.toBe('#ff0000')
    return color
  })
  expect(validations).toBe(0)
  await page.clock.resume()

  const conflict = page.getByRole('group', { name: /Color/ })
  await expect(conflict).toContainText(picked)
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
    await saveDuringDebounce(page, other, () => changeType ? url.fill('/local') : text.fill('Local'))
    await page.clock.resume()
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

test('a restored colour survives an unrelated save by the editor who cleared it', async ({ page, secondUserPage: other }) => {
  await openBanner(page, other)
  const save = page.getByRole('button', { name: 'Lagre', exact: true })
  const color = editor => editor.locator('.variable.color input[type=hidden][name$="[value]"]')
  await page.locator('.clear-color').click()
  await syncLV(page)
  await save.click()
  await expect(color(other)).toHaveValue('')

  await pickColor(other, '#ff0000')
  await other.getByRole('button', { name: 'Save', exact: true }).click()
  await expect(color(page)).toHaveValue('#ff0000')
  await page.getByLabel('Title', { exact: true }).fill('Another title')
  await save.click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await expect(page.getByLabel('Title', { exact: true })).toHaveValue('Another title')
  await expect(color(page)).toHaveValue('#ff0000')
})

test('using the saved colour replaces a local clear', async ({ page, secondUserPage: other }) => {
  await openBanner(page, other)
  await page.locator('.clear-color').click()
  await syncLV(page)
  await pickColor(other, '#0000ff')
  await other.getByRole('button', { name: 'Save', exact: true }).click()
  await page.getByRole('button', { name: 'Bruk lagret verdi' }).click()
  await expect(page.locator('.color-hex')).toHaveText('#0000ff')
  await page.getByRole('button', { name: 'Lagre', exact: true }).click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await expect(page.locator('.color-hex')).toHaveText('#0000ff')
})

test('a pending URL follows the link when setup moves it after a text field', async ({ page, secondUserPage: other }) => {
  await openBanner(page)
  await page.locator('.link-preview').click()
  const dialog = page.getByRole('dialog')
  const url = dialog.locator('.link-picker-url').getByLabel('URL', { exact: true })
  const title = page.getByLabel('Title', { exact: true })
  const rows = page.locator('.variable')
  await expect(rows.first()).toHaveClass(/link/)
  const name = await url.getAttribute('name')
  const id = await url.getAttribute('id')
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  await url.fill('/draft')
  expect((await other.request.post('/e2e/setup_fixtures/reorder-global-controls')).ok()).toBe(true)
  await expect(rows.nth(1)).toHaveClass(/link/)
  await expect(title).toHaveValue('Original')
  await expect(url).toHaveAttribute('name', name)
  await expect(url).toHaveAttribute('id', id)
  await expect(url).toHaveValue('/draft')
  await page.clock.resume()
  await dialog.getByRole('button', { name: 'Ferdig' }).click()
  await page.getByRole('button', { name: 'Lagre', exact: true }).click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await expect(title).toHaveValue('Original')
  await expect(page.locator('.link-preview')).toContainText('/draft')
})

test.describe('local date and time', () => {
  test.use({ timezoneId: 'America/New_York' })

  test('a datetime without an offset keeps its stored value until edited', async ({ page }) => {
    await openBanner(page)
    const original = '2026-12-01T10:30:45.250'
    const title = page.getByLabel('Title', { exact: true })
    const picker = page.locator('[phx-hook="Brando.DateTimePicker"]')
    const shown = picker.locator('input:visible')
    const stored = picker.locator('input[name]')
    const save = page.getByRole('button', { name: 'Lagre', exact: true })
    await expect(picker.locator('[data-timezone]')).toHaveText('America/New_York')
    await expect(shown).toHaveValue('1 Des 2026, 10:30')
    await expect(stored).toHaveValue(original)
    await shown.click()
    await expect(page.locator('.flatpickr-calendar.open')).toBeVisible()
    await title.click()
    await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
    await expect(stored).toHaveValue(original)
    await title.fill('Changed')
    await save.click()
    await syncLV(page)
    await page.reload()
    await syncLV(page)
    await expect(title).toHaveValue('Changed')
    await expect(picker).toHaveAttribute('data-value', original)
    await expect(stored).toHaveValue(original)
    await shown.fill('2 Des 2026, 10:30')
    await shown.press('Enter')
    await expect(stored).toHaveValue('2026-12-02T15:30:00.000Z')
    await save.click()
    await syncLV(page)
    await page.reload()
    await syncLV(page)
    await expect(shown).toHaveValue('2 Des 2026, 10:30')
  })

  test('a minute change and a clear reach the other editor’s datetime picker', async ({ page, secondUserPage: other }) => {
    await openBanner(page, other)
    const mine = page.locator('[phx-hook="Brando.DateTimePicker"]')
    const theirs = other.locator('[phx-hook="Brando.DateTimePicker"]')
    const shown = mine.locator('input:visible')
    await shown.fill('1 Des 2026, 10:45')
    await shown.press('Enter')
    await page.getByRole('button', { name: 'Lagre', exact: true }).click()
    await expect(theirs.locator('input[name]')).toHaveValue('2026-12-01T15:45:00.000Z')
    await expect(theirs.locator('input:visible')).toHaveValue('1 Dec 2026, 10:45')

    await theirs.getByRole('button', { name: 'Clear' }).click()
    await other.getByRole('button', { name: 'Save', exact: true }).click()
    await expect(mine.locator('input[name]')).toHaveValue('')
    await expect(shown).toHaveValue('')
  })
})
