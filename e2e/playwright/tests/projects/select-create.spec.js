import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Issue #4179: a select with `form:` creates an entry from its picker and
// selects it. The project form's client select creates clients with the
// client's `:quick` form, published by its default params so the select's
// options (published clients) hold the new one.

async function fixture(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

test('a client created from the project form becomes its client and is saved with it', async ({ page, secondUserPage }) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  const client = await fixture(page, 'E2eProject.Projects.Client', { name: 'First client', slug: 'first-client', status: 'published', language: 'en' })
  const project = await fixture(page, 'E2eProject.Projects.Project', {
    title: 'Client switch', slug: 'client-switch', introduction: '<p>Intro</p>', client_id: client.id, status: 'draft', language: 'en',
  })

  await page.goto(`/admin/projects/projects/update/${project.id}`)
  await syncLV(page)
  // Another editor on the entry, who sees the field change as from a click
  // on an option (field sync)
  await secondUserPage.goto(`/admin/projects/projects/update/${project.id}`)
  await syncLV(secondUserPage)
  const theirLabel = secondUserPage.locator('.brando-form [data-field-presence="project[client_id]"]')

  const field = page.locator('#project_client_id-field-wrapper')
  const value = page.locator('input[type="hidden"][name="project[client_id]"]')
  const label = field.locator('.select-label')
  const saveState = page.locator('.draft-save-state').first()
  await expect(value).toHaveValue(String(client.id))
  await expect(saveState).toHaveAttribute('data-state', 'clean')

  await field.locator('.button-edit').click()
  const picker = page.getByRole('dialog', { name: 'Select option' })
  await expect(picker).toBeVisible()
  await picker.getByRole('button', { name: 'Create client' }).click()

  const create = page.getByRole('dialog', { name: 'Create client' })
  await expect(create).toBeVisible()
  await create.getByLabel('Name', { exact: true }).fill('Fresh client')
  await create.getByLabel('Slug', { exact: true }).fill('fresh-client')
  await syncLV(page)
  await create.getByRole('button', { name: 'Save', exact: true }).click()

  // The dialogs close and the field holds the new client before any save
  await expect(create).toBeHidden()
  await expect(picker).toBeHidden()
  await expect(label).toHaveText('Fresh client')
  await expect(value).not.toHaveValue(String(client.id))
  await expect(value).not.toHaveValue('')
  const created = await value.inputValue()
  // The form took the change as from a click on an option
  await expect(saveState).toHaveAttribute('data-state', 'dirty')
  await expect(secondUserPage.locator('input[type="hidden"][name="project[client_id]"]')).toHaveValue(created)
  await expect(secondUserPage.locator('#project_client_id-field-wrapper .select-label')).toHaveText('Fresh client')
  await expect(theirLabel).not.toHaveAttribute('data-dirty-by')

  // A parent re-render keeps it
  await page.getByLabel('Title', { exact: true }).fill('Client switched')
  await syncLV(page)
  await expect(value).toHaveValue(created)
  await expect(label).toHaveText('Fresh client')

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/projects\/projects(\?|$)/)

  await page.goto(`/admin/projects/projects/update/${project.id}`)
  await syncLV(page)
  await expect(page.locator('input[type="hidden"][name="project[client_id]"]')).toHaveValue(created)
  await expect(page.locator('#project_client_id-field-wrapper .select-label')).toHaveText('Fresh client')
})

// A select without `update_relation:` (the inline row's `:client` form):
// the parent form keeps the new client only through the browser's
// `b:select-option`, so another field's edit and the save keep it.
test('a select without update_relation keeps the created client through other edits and the save', async ({ page }) => {
  const client = await fixture(page, 'E2eProject.Projects.Client', { name: 'Plain client', slug: 'plain-client', status: 'published', language: 'en' })
  const row = await fixture(page, 'E2eProject.Projects.InlineRow', { title: 'Plain row', status: 'published', client_id: client.id })

  await page.goto(`/admin/projects/inline_rows/client/${row.id}`)
  await syncLV(page)

  const field = page.locator('#inline_row_client_id-field-wrapper')
  const value = page.locator('input[type="hidden"][name="inline_row[client_id]"]')
  const label = field.locator('.select-label')
  await expect(value).toHaveValue(String(client.id))

  await field.locator('.button-edit').click()
  const picker = page.getByRole('dialog', { name: 'Select option' })
  await picker.getByRole('button', { name: 'Create client' }).click()
  const create = page.getByRole('dialog', { name: 'Create client' })
  await expect(create).toBeVisible()
  await create.getByLabel('Name', { exact: true }).fill('Plain new client')
  await create.getByLabel('Slug', { exact: true }).fill('plain-new-client')
  await syncLV(page)
  await create.getByRole('button', { name: 'Save', exact: true }).click()
  await expect(create).toBeHidden()
  await expect(label).toHaveText('Plain new client')
  const created = await value.inputValue()
  expect(created).not.toBe(String(client.id))

  // Another field's edit sends the form again: the select keeps the client
  await page.getByLabel('Title', { exact: true }).fill('Plain row edited')
  await syncLV(page)
  await expect(value).toHaveValue(created)
  await expect(label).toHaveText('Plain new client')

  await page.evaluate(() => {
    window.rowSaved = false
    window.addEventListener('phx:b:draft-reset', () => { window.rowSaved = true }, { once: true })
  })
  await page.keyboard.press('ControlOrMeta+s')
  await page.waitForFunction(() => window.rowSaved)

  await page.reload()
  await syncLV(page)
  await expect(page.locator('input[type="hidden"][name="inline_row[client_id]"]')).toHaveValue(created)
  await expect(page.locator('#inline_row_client_id-field-wrapper .select-label')).toHaveText('Plain new client')
})
