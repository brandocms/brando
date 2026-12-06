import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Issue #4130: a required radio group with nothing chosen shows its error
// after a failed save, as other inputs do, until a choice is made. This form
// draws the status as plain radios, in the body and in each row. A row's
// group keeping its choice through a drag and a save is in
// dragged-row-choices.spec.js.

test('a save with nothing chosen marks the radio group until a choice is made', async ({ page }) => {
  await page.goto('/admin/projects/clients/create/radio-status')
  await syncLV(page)

  const status = page.getByRole('radiogroup', { name: 'Status' })
  const errors = page.locator('#client_status-error')
  await expect(status).toHaveAttribute('aria-describedby', 'client_status-instructions client_status-error')

  // An edit before the save does not mark it
  await page.getByLabel('Name', { exact: true }).fill('Without a status')
  await syncLV(page)
  await expect(status).not.toHaveAttribute('aria-invalid', 'true')

  await page.getByTestId('submit').click()
  await syncLV(page)

  await expect(status).toHaveAttribute('aria-invalid', 'true')
  await expect(errors.locator('.field-error')).toHaveCount(1)

  const alert = page.locator('dialog.admin-dialog')
  await alert.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(alert).toBeHidden()
  await expect(errors.locator('.field-error')).toBeVisible()
  // The group is the first error, so focus lands on one of its radios
  await expect(status.getByRole('radio').first()).toBeFocused()

  // Another field's edit leaves it marked
  await page.getByLabel('Name', { exact: true }).fill('Still without a status')
  await syncLV(page)
  await expect(status).toHaveAttribute('aria-invalid', 'true')

  await status.getByText('Draft', { exact: true }).click()
  await syncLV(page)
  await expect(status).not.toHaveAttribute('aria-invalid', 'true')
  await expect(errors.locator('.field-error')).toHaveCount(0)
})
