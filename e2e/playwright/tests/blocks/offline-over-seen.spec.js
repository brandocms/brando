import { test, expect } from '../../test-support/setupAuth'
import { syncLV, entrySaved, routeLiveSocket, dropConnection, restoreConnection, workStored } from '../../utils'

// What an editor types offline goes in when they had seen what it replaces, and stays
// out when a colleague has changed that. What they had seen is what the server drew
// last in the control (`assets/src/Presence/drawn.js`), whatever kind it is.

const notice = page => page.getByTestId('typed-over')
const heading = (page, n = 0) => page.locator('.header-block textarea').nth(n)

const openLongPage = async (page, ...others) => {
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 2 } })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()
  await openAll(`/admin/pages/update/${id}`, page, ...others)
  for (const on of [page, ...others]) await expect(on.locator('.header-block textarea')).toHaveCount(2, { timeout: 30000 })
}

const openAll = async (path, page, ...others) => {
  await routeLiveSocket(page)
  for (const on of [page, ...others]) {
    await on.goto(path)
    await syncLV(on)
  }
}

const openProject = async (page, ...others) => {
  const factory = async (schema, attributes) => {
    const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
    expect(response.ok(), await response.text()).toBeTruthy()
    return response.json()
  }
  const client = await factory('E2eProject.Projects.Client', { name: 'MyApp', slug: 'my-app', status: 'published', language: 'en' })
  const project = await factory('E2eProject.Projects.Project', {
    title: 'A project', slug: 'a-project', client_id: client.id, introduction: '<p>Drawn.</p>', status: 'draft', language: 'en', full_case: false,
  })
  await openAll(`/admin/projects/projects/update/${project.id}`, page, ...others)
}

const save = async page => {
  const saved = entrySaved(page)
  await page.keyboard.press('ControlOrMeta+s')
  await saved
  await syncLV(page)
}

// Also from a control that is in a drawer
const set = (field, value) => field.evaluate((input, value) => {
  input.value = value
  input.dispatchEvent(new Event('input', { bubbles: true }))
  input.dispatchEvent(new Event('blur'))
}, value)

const introduction = page => page.getByRole('textbox', { name: 'Introduction', exact: true })
const title = page => page.getByLabel('Title', { exact: true })
const status = (page, value) => page.locator(`input[type=radio][name="project[status]"][value="${value}"]`)

test('typing on in a block after a save, offline, asks nothing', async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  await openLongPage(page, peer)
  await heading(page).fill('Saved')
  await save(page)
  await dropConnection(page)
  await heading(page).fill('Saved, and more')
  await restoreConnection(page)
  await workStored(page)
  await expect(heading(page)).toHaveValue('Saved, and more')
  await expect(notice(page)).toHaveCount(0)

  // A colleague saves it, and works elsewhere in the entry
  await expect(heading(peer)).toHaveValue('Saved, and more')
  await save(peer)
  await dropConnection(page)
  await heading(page).fill('Saved, and more, and more')
  await heading(peer, 1).fill('By the colleague')
  await heading(peer, 1).blur()
  await workStored(peer)
  await restoreConnection(page)
  await workStored(page)
  await expect(heading(page, 1)).toHaveValue('By the colleague')
  await expect(heading(peer)).toHaveValue('Saved, and more, and more')
  await expect(notice(page)).toHaveCount(0)
})

test('a choice, a tick and rich text of an editor who is alone go in', async ({ page }) => {
  test.setTimeout(60000)
  await openProject(page)
  // Typed in once before
  await introduction(page).fill('Typed.')
  await save(page)
  await dropConnection(page)
  await introduction(page).fill('Typed on.')
  await status(page, 'pending').evaluate(radio => radio.click())
  await page.locator('input[type=checkbox][name="project[full_case]"]').evaluate(box => box.click())
  await restoreConnection(page)
  await workStored(page)
  await expect(introduction(page)).toHaveText('Typed on.')
  await expect(status(page, 'pending')).toBeChecked()
  await expect(page.locator('input[type=checkbox][name="project[full_case]"]')).toBeChecked()
  await expect(notice(page)).toHaveCount(0)
})

const openClient = async (page, inline_rows) => {
  const attributes = { name: 'MyApp', slug: 'my-app', status: 'draft', language: 'en', inline_rows }
  const response = await page.request.post('/__e2e/db/factory', { data: { schema: 'E2eProject.Projects.Client', attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  await openAll(`/admin/projects/clients/update/${(await response.json()).id}`, page)
}

const inlineRows = page => page.locator('#client_inline_rows-sortable > .subform-entry')

test('a row an editor who is alone takes out goes, whatever is in it', async ({ page }) => {
  const filled = {
    title: 'Filled', slug: 'filled', key: 'k', notes: 'Two\nlines', email: 'a@example.com', phone: '1', amount: 4, starts_on: '2027-01-01',
    starts_at: '2027-01-01T12:00:00Z', color: '#112233', kind: 'exhibition', featured: true, confirmed: false, aliases: ['a', 'b'],
  }
  await openClient(page, [filled, { title: 'Empty' }, { title: 'Stays' }].map((row, sequence) => ({ sequence, status: 'published', ...row })))
  await page.getByRole('button', { name: 'Inline fields' }).click()
  const rows = inlineRows(page)
  await expect(rows).toHaveCount(3)
  await syncLV(page)
  await dropConnection(page)
  for (const n of [0, 1]) await rows.nth(n).locator('.subform-delete').click()
  await restoreConnection(page)
  await workStored(page)
  await expect(notice(page)).toHaveCount(0)
  await expect(rows).toHaveCount(1)
  await expect(rows.locator('input[name$="[title]"]')).toHaveValue('Stays')
})

// A `default:` is drawn, and the server has nothing there yet. What is typed in another
// input posts the form with it, and the session has what was typed alone.
const newRow = async page => {
  await page.getByRole('button', { name: 'Inline fields' }).click()
  await page.locator('#client_inline_rows-table .add-entry-button').click()
  await expect(inlineRows(page)).toHaveCount(1)
  return inlineRows(page)
}

const withDefaults = {
  'a new row of a saved entry': async page => {
    await openClient(page, [])
    return newRow(page)
  },
  'a new row of a new entry': async page => {
    await openAll('/admin/projects/clients/create', page)
    return newRow(page)
  },
  'a new entry': async page => {
    await openAll('/admin/projects/inline_rows/create/defaults', page)
    return page.locator('form.main-form')
  },
}

for (const [where, open] of Object.entries(withDefaults)) for (const typed of [false, true]) {
  test(`pickers in ${where} go in over their defaults for an editor who is alone${typed ? ', also once they have typed there' : ''}`, async ({ page }) => {
    test.setTimeout(60000)
    const row = await open(page)
    await syncLV(page)
    const input = name => row.locator(`input[name$="[${name}]"]`)
    if (typed) {
      await input('title').fill('Typed')
      await workStored(page)
    }
    await expect(input('starts_on')).toHaveValue('2027-01-01')
    await expect(input('color')).toHaveValue('#112233')

    await dropConnection(page)
    await input('starts_on').evaluate(input => input._flatpickr.setDate('2027-02-02', true))
    await input('starts_at').evaluate(input => input._flatpickr.setDate('2027-02-02T10:00:00Z', true))
    await row.locator('.picker-target').click()
    await page.locator('.picker_editor input').fill('#445566')
    await page.locator('.picker_done button').click()
    await expect(input('color')).toHaveValue('#445566')
    await restoreConnection(page)
    await workStored(page)

    await expect(notice(page)).toHaveCount(0)
    await expect(input('starts_on')).toHaveValue('2027-02-02')
    await expect(input('starts_at')).toHaveValue('2027-02-02T10:00:00.000Z')
    await expect(input('color')).toHaveValue('#445566')
  })
}

test('rich text a colleague has saved since stays, and what was seen of theirs is typed over', async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  await openProject(page, peer)
  // Typed in once, and changed by a colleague after that
  await introduction(page).fill('By the editor.')
  await title(page).focus()
  await workStored(page)
  await expect(introduction(peer)).toHaveText('By the editor.')
  await introduction(peer).fill('By the colleague.')
  await title(peer).focus()
  await save(peer)
  await expect(introduction(page)).toHaveText('By the colleague.')

  await dropConnection(page)
  await introduction(page).fill('Over that, offline.')
  await restoreConnection(page)
  await workStored(page)
  await expect(introduction(peer)).toHaveText('Over that, offline.')
  await expect(notice(page)).toHaveCount(0)

  await dropConnection(page)
  await introduction(page).fill('Unseen by the colleague.')
  await introduction(peer).fill('Unseen by the editor.')
  await title(peer).focus()
  await save(peer)
  await restoreConnection(page)
  await expect(introduction(page)).toHaveText('Unseen by the editor.')
  await expect(notice(page)).toContainText('changed Introduction while you were away')
})

test("a textarea that was empty, and an input of a site's own widget", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  await openLongPage(page, peer)
  const description = on => on.locator('[name="page[meta_description]"]')
  await set(description(peer), 'By the colleague')
  await expect(description(page)).toHaveValue('By the colleague')

  await dropConnection(page)
  await set(description(page), 'Over that')
  // Nothing says what a widget of a site's own writes over in its hidden input
  await page.locator('[name="page[uri]"]').evaluate(input => { input.type = 'hidden' })
  await set(page.locator('[name="page[uri]"]'), 'by-a-widget')
  await restoreConnection(page)
  await workStored(page)
  await expect(description(peer)).toHaveValue('Over that')
  await expect(peer.locator('[name="page[uri]"]')).toHaveValue('by-a-widget')
  await expect(notice(page)).toHaveCount(0)

  // It asks when a colleague has something there that isn't saved
  await dropConnection(page)
  await page.locator('[name="page[uri]"]').evaluate(input => { input.type = 'hidden' })
  await set(page.locator('[name="page[uri]"]'), 'by-a-widget-again')
  await peer.getByLabel('URI').fill('by-the-colleague')
  await peer.getByLabel('URI').blur()
  await workStored(peer)
  await restoreConnection(page)
  await expect(notice(page)).toContainText('changed URI while you were away')
  await expect(peer.getByLabel('URI')).toHaveValue('by-the-colleague')
})
