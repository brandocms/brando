import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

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
