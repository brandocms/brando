import { test, expect } from '../../test-support/setupAuth'
import { syncLV, setEntryStatus } from '../../utils'

// Issue #4109: a create form saved without a status marks the heading's
// status control as other fields are marked, until a status is chosen.
test('a save without a status marks the status control until one is chosen', async ({ page }) => {
  // This form gives a new category no status
  await page.goto('/admin/projects/categories/create/unset-status')
  await syncLV(page)

  const trigger = page.getByTestId('status-trigger')
  const errors = page.locator('#category_status-error')
  await expect(trigger).not.toHaveAttribute('aria-invalid', 'true')
  await expect(trigger).toHaveAttribute('aria-describedby', 'category_status-error')

  await page.getByLabel('Title', { exact: true }).fill('Without a status')
  await page.getByTestId('submit').click()
  await syncLV(page)

  await expect(trigger).toHaveAttribute('aria-invalid', 'true')
  await expect(errors.locator('.field-error')).toHaveCount(1)
  // The status is the first error, so focus lands on it when the alert closes
  const alert = page.locator('dialog.admin-dialog')
  await alert.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(alert).toBeHidden()
  await expect(trigger).toBeFocused()

  // Another field's edit leaves it marked
  await page.getByLabel('Title', { exact: true }).fill('Still without a status')
  await syncLV(page)
  await expect(trigger).toHaveAttribute('aria-invalid', 'true')

  await setEntryStatus(page, 'draft')
  await syncLV(page)
  await expect(trigger).not.toHaveAttribute('aria-invalid', 'true')
  await expect(errors.locator('.field-error')).toHaveCount(0)
})
