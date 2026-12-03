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

// Issue #4123: outside the entry layout the status is in the form's body,
// and a subform row has the compact one. A save without a status marks
// both as other fields are marked, until a status is chosen.
test('a save without a status marks the status in the body and in a row', async ({ page }) => {
  // This form gives a new client and its rows no status
  await page.goto('/admin/projects/clients/create/unset-status')
  await syncLV(page)

  const status = page.getByRole('radiogroup', { name: 'Status' })
  const statusErrors = page.locator('#client_status-error')
  await expect(status).toHaveAttribute('aria-describedby', 'client_status-instructions client_status-error')

  const table = page.locator('.subform--table')
  await table.getByRole('button', { name: 'Add entry' }).click()
  const rowTrigger = page.locator('#status-dropdown-client_inline_rows_0_status-trigger')
  await expect(rowTrigger).toBeVisible()
  await syncLV(page)

  // An edit before the save marks neither
  await page.getByLabel('Name', { exact: true }).fill('Without a status')
  await syncLV(page)
  await expect(status).not.toHaveAttribute('aria-invalid', 'true')
  await expect(rowTrigger).not.toHaveAttribute('aria-invalid', 'true')

  await page.getByTestId('submit').click()
  await syncLV(page)

  await expect(status).toHaveAttribute('aria-invalid', 'true')
  await expect(statusErrors.locator('.field-error')).toHaveCount(1)
  await expect(rowTrigger).toHaveAttribute('aria-invalid', 'true')
  await expect(rowTrigger).toHaveAttribute(
    'aria-describedby',
    'client_inline_rows_0_status-instructions client_inline_rows_0_status-error'
  )
  await expect(page.locator('#client_inline_rows_0_status-error .field-error')).toHaveCount(1)

  const alert = page.locator('dialog.admin-dialog')
  await alert.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(alert).toBeHidden()
  await expect(statusErrors.locator('.field-error')).toBeVisible()
  // The status is the first error, so focus lands on one of its choices
  await expect(status.getByRole('radio').first()).toBeFocused()
  // In the row, not clipped by the table's scroll box
  await expect(page.locator('#client_inline_rows_0_status-error .field-error')).toBeInViewport({ ratio: 1 })

  // Another field's edit leaves them marked
  await page.getByLabel('Name', { exact: true }).fill('Still without a status')
  await syncLV(page)
  await expect(status).toHaveAttribute('aria-invalid', 'true')
  await expect(rowTrigger).toHaveAttribute('aria-invalid', 'true')

  await status.getByText('Draft', { exact: true }).click()
  await syncLV(page)
  await expect(status).not.toHaveAttribute('aria-invalid', 'true')
  await expect(statusErrors.locator('.field-error')).toHaveCount(0)
  await expect(rowTrigger).toHaveAttribute('aria-invalid', 'true')

  await rowTrigger.click()
  await page.locator('#status-dropdown-client_inline_rows_0_status').getByText('Draft', { exact: true }).click()
  await syncLV(page)
  await expect(rowTrigger).not.toHaveAttribute('aria-invalid', 'true')
})
