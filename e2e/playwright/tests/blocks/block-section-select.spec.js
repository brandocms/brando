import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The settings of a section have two selects, its template's and its palette's. Each has
// an input for where the choice is from, and tells of both, one after the other. Another
// editor has chosen since the page was opened: choosing again what was there before is the
// editor's own choice all the same.
async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

const chosen = (page, field) => page.locator(`.multiselect[data-select-input$='${field}']`)

async function openSettings(page) {
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await page.locator('.btn-palette').click()
  await expect(chosen(page, 'container_id')).toBeVisible()
}

async function choose(page, field, name) {
  await chosen(page, field).getByRole('button', { name: 'Select' }).click()
  await page.locator('.select-modal .options-option').filter({ hasText: name }).click()
}

test('a template and a palette that are chosen again after another editor has chosen are taken', async ({
  page,
  secondUserPage,
}) => {
  test.setTimeout(90000)

  for (const name of ['Tall', 'Narrow']) {
    await factory(page, 'Brando.Content.Container', {
      name, namespace: 'sections', code: '<section>{{ content }}</section>', allow_custom_palette: true,
    })
  }

  for (const name of ['Light', 'Dark']) {
    await factory(page, 'Brando.Content.Palette', { name, key: name.toLowerCase(), namespace: 'sections', status: 'published' })
  }

  expect((await page.request.post('/e2e/setup_fixtures/linked-preview')).ok()).toBe(true)
  await openSettings(page)
  await openSettings(secondUserPage)

  for (const [field, first, other] of [['container_id', 'Tall', 'Narrow'], ['palette_id', 'Light', 'Dark']]) {
    for (const [editor, name] of [[page, first], [secondUserPage, other], [page, first]]) {
      await choose(editor, field, name)
      for (const each of [page, secondUserPage]) await expect(chosen(each, field).locator('.select-label')).toContainText(name)
      await syncLV(editor)
    }
  }

  // It stays when both have heard of all of it, and is saved
  await page.locator('.modal').getByRole('button', { name: 'Close' }).last().click()
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/pages(\?|$)/)
  await openSettings(page)
  await expect(chosen(page, 'container_id').locator('.select-label')).toContainText('Tall')
  await expect(chosen(page, 'palette_id').locator('.select-label')).toContainText('Light')
})
