import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Delete on the source of synchronized translations (#3926): a published
// English page, "Team", with a published Norwegian translation, "Laget"
// (E2EFixtureController :translated_page; pages synchronized, since they have
// a trash). Deleted with it, both go to the trash and come back together.
// The dialog's choice reaches the delete only through the ConfirmClick hook
// (its values and the click again), which needs a browser; the other choices
// and who is offered them: delete_source_dialog_test.exs. The admin is in
// Norwegian, so the locators read its labels; the E2E setup hides the
// toasts, which are asserted by their level.

test.beforeEach(async ({ page }) => {
  expect((await page.request.post('/e2e/synchronized-pages/on')).ok()).toBe(true)
  expect((await page.request.post('/e2e/setup_fixtures/admin-language-no')).ok()).toBe(true)
  await page.setViewportSize({ width: 1440, height: 1000 })
})

// Synchronized pages are application config, which outlives the test's sandbox.
test.afterEach(async ({ page }) => {
  expect((await page.request.post('/e2e/synchronized-pages/off')).ok()).toBe(true)
})

const pageRow = (page, title) =>
  page.locator('.list-row').filter({ has: page.getByRole('link', { name: title, exact: true }) })

test('deletes a source with its translation, and restoring the source brings both back', async ({ page }) => {
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  const response = await page.request.post('/e2e/translated-page')
  expect(response.ok(), await response.text()).toBe(true)

  await page.goto('/admin/pages')
  await syncLV(page)

  const row = pageRow(page, 'Team')
  await row.getByTestId('circle-dropdown-button').click()
  await row.getByRole('button', { name: 'Slett', exact: true }).click()
  const dialog = page.getByRole('dialog')
  await expect(dialog).toBeVisible()
  await expect(dialog.getByText('Laget', { exact: true })).toBeVisible()
  await expect(dialog.getByRole('radio', { name: 'Slett dem med den' })).toBeChecked()

  await dialog.getByRole('button', { name: 'Slett', exact: true }).click()
  await expect(dialog).toBeHidden()
  await expect(page.locator('.toast--success')).toHaveCount(1)
  await syncLV(page)
  await expect(pageRow(page, 'Team')).toHaveCount(0)

  // In the trash (the list shows the content language's); restored, the
  // source is back with its translation among its language versions. The
  // status filters patch the list in place: leaving the page would make the
  // presence tracker wait on the admin user, whom the setup changed.
  await page.getByRole('button', { name: /Slettet/ }).click()
  await syncLV(page)
  const trashed = page.locator('.list-row').filter({ hasText: 'Team' })
  await trashed.getByTestId('circle-dropdown-button').click()
  await trashed.getByRole('button', { name: 'Gjenopprett' }).click()
  await expect(page.locator('.toast--success')).toHaveCount(2)
  await syncLV(page)
  await expect(trashed).toHaveCount(0)

  await page.getByRole('button', { name: /Publisert/ }).click()
  await syncLV(page)
  await expect(pageRow(page, 'Team')).toHaveCount(1)
  await expect(pageRow(page, 'Team').getByRole('link', { name: /NO/ })).toHaveCount(1)

  expect(errors).toEqual([])
})
