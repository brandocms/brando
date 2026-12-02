import { test, expect } from '../../test-support/setupAuth'
import { awaitBlockDebounce, syncLV } from '../../utils'

// West of Greenwich, where a date alone read as midnight UTC falls on the day
// before
test.use({ timezoneId: 'America/New_York' })

const setup = async page => {
  expect((await page.request.post('/e2e/setup_fixtures/dated-meta-page')).ok()).toBe(true)
}

const rendered = async page => {
  const response = await page.request.get('/dated-projects')
  expect(response.ok()).toBe(true)
  return response.text()
}

const open = async page => {
  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Dated projects', exact: true }).click()
  await syncLV(page)
}

const save = async page => {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await syncLV(page)
}

const startsAt = page => {
  const picker = page.locator('.identifier-meta [phx-hook="Brando.DateTimePicker"]')
  return {
    stored: picker.locator('input[name$="[starts_at]"]'),
    shown: picker.locator('input').filter({ visible: true })
  }
}

// A selection datasource's `datetime` meta field gets the date and time
// picker. One filled before it had that picker holds a date alone; the picker
// shows that day and leaves the value as stored until the editor picks another.
test('a datetime meta field holding a date alone keeps it until changed', async ({ page }) => {
  await setup(page)
  expect(await rendered(page)).toContain('<p class="starts">2026-12-01</p>')

  await open(page)
  const meta = page.locator('.identifier-meta')
  const { stored, shown } = startsAt(page)

  await expect(meta.locator('[phx-hook="Brando.DatePicker"]')).toHaveCount(1)
  await expect(shown).toHaveValue('Tue 01/12/26 @ 00:00')
  await expect(stored).toHaveValue('2026-12-01')

  // Looking is not changing: flatpickr writes the date and time it shows
  // whenever its calendar closes. Opened and dismissed by a click elsewhere,
  // by Escape, and focused and left by Tab, the field keeps its date alone.
  await shown.click()
  await expect(page.locator('.flatpickr-calendar.open')).toBeVisible()
  await page.locator('#brando-main').click({ position: { x: 5, y: 5 } })
  await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
  await expect(stored).toHaveValue('2026-12-01')

  await shown.click()
  await page.locator('.flatpickr-calendar.open .flatpickr-day.selected').focus()
  await page.keyboard.press('Escape')
  await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
  await expect(stored).toHaveValue('2026-12-01')

  await shown.focus()
  await page.keyboard.press('Tab')
  await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
  await expect(stored).toHaveValue('2026-12-01')
  await expect(shown).toHaveValue('Tue 01/12/26 @ 00:00')

  // Another field in the same block posts the whole block form, the start
  // time with it
  await meta.getByRole('button', { name: 'Day', exact: true }).click()
  await meta.locator('[phx-hook="Brando.DatePicker"] input').filter({ visible: true }).click()
  await page
    .locator('.flatpickr-calendar.open .flatpickr-day:not(.prevMonthDay):not(.nextMonthDay)')
    .first()
    .click()
  await syncLV(page)
  await expect(stored).toHaveValue('2026-12-01')
  await save(page)

  let html = await rendered(page)
  expect(html).toContain('<p class="starts">2026-12-01</p>')
  // A date alone under a format that asks for its time prints as stored
  expect(html).toContain('<p class="starts-formatted">2026-12-01</p>')

  // Picking a day writes a date and time in UTC: midnight in New York
  await open(page)
  await shown.click()
  await page.locator('.flatpickr-calendar.open .flatpickr-day[aria-label="December 2, 2026"]').click()
  await page.keyboard.press('Escape')
  await expect(stored).toHaveValue('2026-12-02T05:00:00.000Z')
  await syncLV(page)
  await save(page)

  html = await rendered(page)
  expect(html).toContain('<p class="starts">2026-12-02T05:00:00.000Z</p>')
  // In the site's time zone, Europe/Oslo
  expect(html).toContain('<p class="starts-formatted">02.12.2026 06:00</p>')
})

// Typing a date over a date alone writes the date and time typed
test('a date typed into a datetime meta field holding a date alone is saved', async ({ page }) => {
  await setup(page)
  await open(page)
  const { stored, shown } = startsAt(page)
  await expect(stored).toHaveValue('2026-12-01')

  await shown.fill('Thu 03/12/26 @ 09:30')
  await shown.press('Enter')
  await expect(stored).toHaveValue('2026-12-03T14:30:00.000Z')
  await syncLV(page)
  await save(page)

  expect(await rendered(page)).toContain('<p class="starts">2026-12-03T14:30:00.000Z</p>')
})

// Another field in the same block posts the whole block form, the start
// time with it
const changeOtherField = async page => {
  const meta = page.locator('.identifier-meta')
  await meta.getByRole('button', { name: 'Day', exact: true }).click()
  await meta.locator('[phx-hook="Brando.DatePicker"] input').filter({ visible: true }).click()
  await page
    .locator('.flatpickr-calendar.open .flatpickr-day:not(.prevMonthDay):not(.nextMonthDay)')
    .first()
    .click()
  await syncLV(page)
}

const clickElsewhere = page => page.locator('#brando-main').click({ position: { x: 5, y: 5 } })

// Flatpickr reads the text when a click elsewhere closes the picker, without
// its change: the date and time typed is the value all the same
test('a date and time typed into a datetime meta field and left by a click elsewhere is saved', async ({
  page
}) => {
  await setup(page)
  await open(page)
  const { stored, shown } = startsAt(page)
  await expect(stored).toHaveValue('2026-12-01')

  await shown.click()
  await shown.fill('Tue 01/12/26 @ 14:00')
  await clickElsewhere(page)
  await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
  await expect(shown).toHaveValue('Tue 01/12/26 @ 14:00')
  await expect(stored).toHaveValue('2026-12-01T19:00:00.000Z')

  await changeOtherField(page)
  await expect(stored).toHaveValue('2026-12-01T19:00:00.000Z')
  await save(page)

  expect(await rendered(page)).toContain('<p class="starts">2026-12-01T19:00:00.000Z</p>')
})

// The hour field writes the date and time when it loses focus, after the
// calendar has closed; unchanged, the date alone stays
test('focusing the hour of a datetime meta field holding a date alone does not change it', async ({
  page
}) => {
  await setup(page)
  await open(page)
  const { stored, shown } = startsAt(page)
  await expect(stored).toHaveValue('2026-12-01')

  await shown.click()
  await page.locator('.flatpickr-calendar.open .flatpickr-hour').click()
  await clickElsewhere(page)
  await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
  await expect(page.locator('.flatpickr-hour:focus')).toHaveCount(0)
  await expect(stored).toHaveValue('2026-12-01')

  await changeOtherField(page)
  await expect(stored).toHaveValue('2026-12-01')
  await save(page)

  expect(await rendered(page)).toContain('<p class="starts">2026-12-01</p>')
})

// Flatpickr sends a time change 300 ms after it, when the calendar may
// already have closed: here by Escape, which leaves the hour field first
test('a time changed just before the picker closes is saved', async ({ page }) => {
  await setup(page)
  await open(page)
  const { stored, shown } = startsAt(page)
  await expect(stored).toHaveValue('2026-12-01')

  await shown.click()
  const hourUp = page.locator('.flatpickr-calendar.open .numInputWrapper:has(.flatpickr-hour) .arrowUp')
  // The value the form receives with flatpickr's delayed change
  const sent = stored.evaluate(
    input =>
      new Promise(resolve =>
        input.addEventListener('input', () => resolve(input.value), { once: true })
      )
  )
  await hourUp.click()
  await page.keyboard.press('Escape')
  await expect(page.locator('.flatpickr-calendar.open')).toHaveCount(0)
  await expect(shown).toHaveValue('Tue 01/12/26 @ 01:00')
  expect(await sent).toBe('2026-12-01T06:00:00.000Z')
  await expect(stored).toHaveValue('2026-12-01T06:00:00.000Z')
  await awaitBlockDebounce(page)
  await save(page)

  expect(await rendered(page)).toContain('<p class="starts">2026-12-01T06:00:00.000Z</p>')
})

// On a phone flatpickr hands over to the browser's own picker and formats the
// value itself. The meta field keeps flatpickr's calendar there, so a date
// alone stays as stored, as on a desktop.
test('a datetime meta field holding a date alone keeps it on a phone', async ({ page }) => {
  await page.addInitScript(() => {
    const userAgent = `${navigator.userAgent} iPhone`
    Object.defineProperty(navigator, 'userAgent', { get: () => userAgent })
  })
  await setup(page)
  await open(page)
  const meta = page.locator('.identifier-meta')
  const { stored, shown } = startsAt(page)
  await expect(stored).toHaveValue('2026-12-01')
  await expect(shown).toHaveValue('Tue 01/12/26 @ 00:00')

  // The date picker is the browser's own on a phone
  await meta.getByRole('button', { name: 'Day', exact: true }).click()
  await meta.locator('[phx-hook="Brando.DatePicker"] input.flatpickr-mobile').fill('2026-12-05')
  await syncLV(page)
  await expect(stored).toHaveValue('2026-12-01')
  await save(page)

  expect(await rendered(page)).toContain('<p class="starts">2026-12-01</p>')
})
