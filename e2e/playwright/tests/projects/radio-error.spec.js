import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { drag } from '../../test-support/richTextRows'

// Issue #4130: a required radio group with nothing chosen shows its error
// after a failed save, as other inputs do, until a choice is made. This form
// draws the status as plain radios, in the body and in each row.

const rows = page => page.locator('.subform--table .subform-table-body > .subform-entry')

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

test("a row's radio group keeps its choice through a drag reorder and a save", async ({ page }) => {
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'],
      attributes: {
        name: 'Radio rows', slug: 'radio-rows', status: 'draft', language: 'en',
        inline_rows: [
          { title: 'First', sequence: 0, status: 'draft' },
          { title: 'Second', sequence: 1, status: 'published' },
        ],
      },
    },
  })
  expect(response.ok(), await response.text()).toBe(true)
  const { id } = await response.json()
  const url = `/admin/projects/clients/update/${id}/radio-status`

  const title = row => row.getByRole('textbox', { name: 'Title' })
  const chosen = row => row.getByRole('radiogroup', { name: 'Status' }).getByRole('radio', { checked: true })

  await page.goto(url)
  await syncLV(page)
  await expect(rows(page)).toHaveCount(2)

  const saveState = page.locator('.draft-save-state').first()
  await drag(page, rows, 1, 0)
  await expect(title(rows(page).nth(0))).toHaveValue('Second')
  await expect(saveState).toHaveAttribute('data-state', 'dirty')

  // This form saves in place
  await page.getByTestId('submit').click()
  await expect(saveState).toHaveAttribute('data-state', 'clean', { timeout: 15000 })

  await page.goto(url)
  await syncLV(page)
  await expect(title(rows(page).nth(0))).toHaveValue('Second')
  await expect(chosen(rows(page).nth(0))).toHaveAccessibleName('Published')
  await expect(title(rows(page).nth(1))).toHaveValue('First')
  await expect(chosen(rows(page).nth(1))).toHaveAccessibleName('Draft')
})
