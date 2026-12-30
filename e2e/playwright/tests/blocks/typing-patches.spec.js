import { test, expect } from '../../test-support/setupAuth'
import { recordFormPatches } from '../../test-support/formPatches'
import { syncLV } from '../../utils'

async function type(page, input) {
  await input.focus()
  await syncLV(page)
  const finish = await recordFormPatches(page, input, { waitForStored: true })
  await input.press('x')
  const edit = await finish()
  expect(edit.unrelated).toEqual([])
  expect(edit.patches).toBe(1)
  await expect(input).toBeFocused()
  return edit.fields
}

test('typing patches the entry fields or the edited block, leaving other blocks alone', async ({ page }) => {
  const locale = await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
  expect(locale.ok(), await locale.text()).toBeTruthy()
  const events = []
  page.on('websocket', ws => ws.on('framesent', ({ payload }) => {
    if (typeof payload !== 'string') return
    const event = JSON.parse(payload)[4]?.event
    if (['validate', 'validate_block', 'shared_text'].includes(event)) events.push(event)
  }))
  await page.goto('/admin/pages')
  await page.getByRole('link', { name: 'Kulturkalender', exact: true }).first().click()
  await syncLV(page)
  const headings = page.locator('.entry-block .header-block textarea')
  await expect(headings).toHaveCount(2)
  const title = page.getByLabel('Tittel', { exact: true })
  await expect(title).toHaveAttribute('phx-debounce', '120')
  await expect(headings.first()).toHaveAttribute('phx-debounce', '120')
  await expect(page.locator('input[name="page[css_classes]"]')).toHaveCount(1)
  events.length = 0

  // The first validation can reveal errors. The next must skip untouched
  // controls as well. A saved block's first edit changes the assistant hint.
  await type(page, title)
  const fields = await type(page, title)
  expect(fields).toContain('page[title]')
  expect(fields).not.toContain('page[css_classes]')
  expect(fields).not.toContain('page[uri]')
  const hint = page.locator('.block-field-assistant-hint')
  await expect(hint).toBeHidden()
  await type(page, headings.first())
  await expect(hint).toBeVisible()
  await expect(headings.last()).toHaveValue('Utstillinger')
  expect(events).toEqual(['validate', 'validate', 'validate_block'])
})
