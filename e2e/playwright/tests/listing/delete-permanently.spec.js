import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Delete permanently in a listing's trash (#3927): the trash row's menu
// carries the row's `deleted_at` into the push (`ConfirmClick`), and the
// server deletes only the row the menu showed. What the delete takes with
// it and its refusals are in listing_delete_permanently_test.exs.

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBe(true)
  return response.json()
}

const row = (page, title) => page.locator('.list-row').filter({ hasText: title })

async function confirmFromMenu(page, title, action) {
  await row(page, title).getByTestId('circle-dropdown-button').click()
  await row(page, title).getByRole('button', { name: action, exact: true }).click()
  const dialog = page.getByRole('dialog')
  await dialog.getByRole('button', { name: action, exact: true }).click()
  await expect(dialog).toBeHidden()
  await syncLV(page)
}

test('a case in the trash is deleted for good from its row', async ({ page }) => {
  const client = await factory(page, 'E2eProject.Projects.Client', { name: 'Trash client', slug: 'trash-client', status: 'published', language: 'en' })
  await factory(page, 'E2eProject.Projects.Project', {
    title: 'Old case', slug: 'old-case', status: 'draft', language: 'en', client_id: client.id, introduction: '<p>Trashed.</p>',
  })
  await page.goto('/admin/projects/projects')
  await syncLV(page)
  await confirmFromMenu(page, 'Old case', 'Delete')
  await expect(row(page, 'Old case')).toHaveCount(0)

  await page.goto('/admin/projects/projects?status=deleted')
  await syncLV(page)
  await expect(row(page, 'Old case')).toHaveCount(1)
  await confirmFromMenu(page, 'Old case', 'Delete permanently')
  await expect(row(page, 'Old case')).toHaveCount(0)
  await expect(page.locator('.toast--success')).toHaveCount(1)
})
