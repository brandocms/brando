import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// West of Greenwich, where a date alone read as midnight UTC falls on the day
// before
test.use({ timezoneId: 'America/New_York' })

// A selection datasource's `datetime` meta field gets the date and time
// picker. One filled before it had that picker holds a date alone; the picker
// shows that day and leaves the value as stored until the editor picks another.
test('a datetime meta field holding a date alone keeps it until changed', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/dated-meta-page')).ok()).toBe(true)

  const rendered = async () => {
    const response = await page.request.get('/dated-projects')
    expect(response.ok()).toBe(true)
    return response.text()
  }
  const open = async () => {
    await page.goto('/admin/pages')
    await syncLV(page)
    await page.getByRole('link', { name: 'Dated projects', exact: true }).click()
    await syncLV(page)
  }
  const save = async () => {
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/pages$/)
    await syncLV(page)
  }

  expect(await rendered()).toContain('<p class="starts">2026-12-01</p>')

  await open()
  const meta = page.locator('.identifier-meta')
  const startsAt = meta.locator('[phx-hook="Brando.DateTimePicker"]')
  const stored = startsAt.locator('input[name$="[starts_at]"]')
  const shown = startsAt.locator('input').filter({ visible: true })

  await expect(meta.locator('[phx-hook="Brando.DatePicker"]')).toHaveCount(1)
  await expect(shown).toHaveValue('Tue 01/12/26 @ 00:00')
  await expect(stored).toHaveValue('2026-12-01')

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
  await save()

  let html = await rendered()
  expect(html).toContain('<p class="starts">2026-12-01</p>')
  // A date alone under a format that asks for its time prints as stored
  expect(html).toContain('<p class="starts-formatted">2026-12-01</p>')

  // Picking a day writes a date and time in UTC: midnight in New York
  await open()
  await shown.click()
  await page.locator('.flatpickr-calendar.open .flatpickr-day[aria-label="December 2, 2026"]').click()
  await page.keyboard.press('Escape')
  await expect(stored).toHaveValue('2026-12-02T05:00:00.000Z')
  await syncLV(page)
  await save()

  html = await rendered()
  expect(html).toContain('<p class="starts">2026-12-02T05:00:00.000Z</p>')
  // In the site's time zone, Europe/Oslo
  expect(html).toContain('<p class="starts-formatted">02.12.2026 06:00</p>')
})
