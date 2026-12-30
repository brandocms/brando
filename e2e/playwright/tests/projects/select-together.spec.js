import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Two editors and a select. Its hidden input tells the form what was picked in
// the component (`Brando.PublishInput`). A colleague's page draws the same pick,
// and has nothing to tell: its event would come as that editor's own pick, over
// whatever had been picked since.

async function fixture(page, schema, attributes) {
  const data = { schema: `E2eProject.Projects.${schema}`, attributes, creator_id: 1, fields: ['id'] }
  const response = await page.request.post('/__e2e/db/factory', { data })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

// What `page` sends waits from `hold()` until `release()`, in order. `changes`
// are the changes to its forms.
async function holdEvents(page) {
  let holding = false
  const held = []
  const changes = []
  await page.routeWebSocket('**/live/websocket*', socket => {
    const server = socket.connectToServer()
    socket.onMessage(message => {
      if (String(message).includes('"event":"validate"')) changes.push(String(message))
      return holding ? held.push([server, message]) : server.send(message)
    })
  })
  return {
    changes,
    hold: () => { holding = true },
    release: () => {
      holding = false
      for (const [server, message] of held.splice(0)) server.send(message)
    },
  }
}

async function pick(page, field, option) {
  await field.locator('button.button-edit').click()
  await page.locator('.modal:visible .options-option').filter({ hasText: option }).click()
  await expect(field.locator('.select-label')).toHaveText(option)
  await syncLV(page)
}

let ann, bob, held

test.beforeEach(async ({ page, secondUserPage }) => {
  ann = page
  bob = secondUserPage
  held = await holdEvents(bob)
})

async function pickTwiceBeforeTheAnswer({ fieldIn, title, first, second }) {
  held.changes.length = 0
  held.hold()
  await pick(ann, fieldIn(ann), first)
  await expect(fieldIn(bob).locator('.select-label')).toHaveText(first)
  await pick(ann, fieldIn(ann), second)
  await expect(fieldIn(bob).locator('.select-label')).toHaveText(second)
  held.release()

  // Bob's own next change comes after anything his page sent
  await title(bob).fill('By Bob')
  await expect(title(ann)).toHaveValue('By Bob')
  expect(held.changes).toHaveLength(1)
  for (const user of [ann, bob]) await expect(fieldIn(user).locator('.select-label')).toHaveText(second)
}

test.describe('in a field', () => {
  const fieldIn = page => page.locator('#project_client_id-field-wrapper')
  const title = page => page.getByLabel('Title', { exact: true })
  const value = page => page.locator('input[type="hidden"][name="project[client_id]"]')
  let clients

  test.beforeEach(async () => {
    clients = []
    for (const name of ['Alba', 'Birk', 'Cato'])
      clients.push(await fixture(ann, 'Client', { name, slug: name.toLowerCase(), status: 'published', language: 'en' }))
    const project = await fixture(ann, 'Project', {
      title: 'Selects', slug: 'selects', introduction: '<p>Intro</p>', client_id: clients[0].id, status: 'draft', language: 'en',
    })
    for (const user of [ann, bob]) {
      await user.goto(`/admin/projects/projects/update/${project.id}`)
      await syncLV(user)
    }
  })

  test("a colleague's page doesn't answer for a pick that has been changed since", async () => {
    await pickTwiceBeforeTheAnswer({ fieldIn, title, first: 'Birk', second: 'Cato' })
    for (const user of [ann, bob]) await expect(value(user)).toHaveValue(String(clients[2].id))
  })

  test('a colleague can take back a pick, and it reaches the one who made it', async () => {
    await pick(ann, fieldIn(ann), 'Birk')
    await expect(value(bob)).toHaveValue(String(clients[1].id))
    await fieldIn(bob).locator('button.button-edit').click()
    await bob.getByRole('button', { name: 'Reset value' }).click()
    for (const user of [bob, ann]) await expect(value(user)).toHaveValue('')
  })
})

test('in a row, a colleague’s page doesn’t answer for a pick that has been changed since', async () => {
  const inline_rows = [{ sequence: 0, title: 'Row', status: 'published' }]
  const client = await fixture(ann, 'Client', { name: 'Rows', slug: 'rows', status: 'draft', language: 'en', inline_rows })
  const row = page => page.locator('#client_inline_rows-sortable > .subform-entry').first()
  const fieldIn = page => row(page).locator('.brando-input').filter({ has: page.locator('[data-select-input$="_kind"]') })
  for (const user of [ann, bob]) {
    await user.goto(`/admin/projects/clients/update/${client.id}`)
    await syncLV(user)
    await user.getByRole('button', { name: 'Inline fields' }).click()
    await syncLV(user)
  }
  const title = page => row(page).locator('input[name$="[title]"]')
  await pickTwiceBeforeTheAnswer({ fieldIn, title, first: 'Talk', second: 'Exhibition' })
})
