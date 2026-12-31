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

const shows = (page, field, name) => expect(chosen(page, field).locator('.select-label')).toContainText(name)

test.beforeEach(async ({ page }) => {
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
})

// The hidden input of a select sends every new value it is given. What a page was sent of
// another editor's choice comes back late here, when they have chosen again.
test('a page that hears of a choice sends nothing back over a later one', async ({ page, secondUserPage }) => {
  let holding = false
  let heard = ''
  const held = []
  await secondUserPage.routeWebSocket('**/live/websocket*', socket => {
    const server = socket.connectToServer()
    socket.onMessage(message => (holding ? held.push([server, message]) : server.send(message)))
    server.onMessage(message => {
      heard += message
      socket.send(message)
    })
  })
  await openSettings(page)
  await openSettings(secondUserPage)

  holding = true
  await choose(page, 'container_id', 'Tall')
  await shows(secondUserPage, 'container_id', 'Tall')
  await expect.poll(() => held.some(([, message]) => String(message).includes('_publish_input'))).toBe(true)
  heard = ''
  await choose(page, 'container_id', 'Narrow')
  await expect.poll(() => heard).toContain('Narrow')
  holding = false
  for (const [server, message] of held.splice(0)) server.send(message)

  // The page answers with the later choice too, which can put it right. Neither is an
  // edit of the one who did nothing.
  await syncLV(secondUserPage)
  const description = editor => editor.locator('.modal').getByLabel('Block description')
  await description(page).fill('By the first')
  await expect(description(secondUserPage)).toHaveValue('By the first')
  for (const editor of [page, secondUserPage]) await shows(editor, 'container_id', 'Narrow')
  await expect(secondUserPage.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')
})

test('a template and a palette that are chosen again after another editor has chosen are taken', async ({
  page,
  secondUserPage,
}) => {
  await openSettings(page)
  await openSettings(secondUserPage)

  for (const [field, first, other] of [['container_id', 'Tall', 'Narrow'], ['palette_id', 'Light', 'Dark']]) {
    for (const [editor, name] of [[page, first], [secondUserPage, other], [page, first]]) {
      await choose(editor, field, name)
      for (const each of [page, secondUserPage]) await shows(each, field, name)
      await syncLV(editor)
    }
  }

  // It stays when both have heard of all of it, and is saved
  await page.locator('.modal').getByRole('button', { name: 'Close' }).last().click()
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/pages(\?|$)/)
  await openSettings(page)
  await shows(page, 'container_id', 'Tall')
  await shows(page, 'palette_id', 'Light')
})
