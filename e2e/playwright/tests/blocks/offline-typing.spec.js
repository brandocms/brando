import { test, expect } from '../../test-support/setupAuth'
import { syncLV, entrySaved, routeLiveSocket, dropConnection, restoreConnection, workStored } from '../../utils'
import { replies } from '../../test-support/latency'

// A long entry whose connection drops while its editor types. The page sends
// each input by where it is in the entry, so it makes no difference whether
// its block is still on the page, or was never saved.

const longPage = async (page, count) => {
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count } })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  const { id } = await response.json()
  await page.goto(`/admin/pages/update/${id}`)
  await expect(page.locator('.header-block textarea')).toHaveCount(count, { timeout: 30000 })
  await syncLV(page)
}

const save = async page => {
  const saved = entrySaved(page)
  await page.keyboard.press('ControlOrMeta+s')
  await saved
  await page.reload()
}

const values = locator => locator.evaluateAll(inputs => inputs.map(input => input.value))

const addBlock = async (page, namespace, module) => {
  await page.getByRole('button', { name: namespace }).click()
  await expect(page.locator('.module-picker-namespace.active')).toContainText(namespace)
  await page.getByRole('button', { name: module }).click()
}

// By its handle, to just above another
const dragRow = async (page, row, above) => {
  // A wide table can be scrolled past them
  await row.locator('.subform-handle').scrollIntoViewIfNeeded()
  const from = await row.locator('.subform-handle').boundingBox()
  const to = await above.locator('.subform-handle').boundingBox()
  await page.mouse.move(from.x + from.width / 2, from.y + from.height / 2)
  await page.mouse.down()
  await page.mouse.move(to.x + to.width / 2, to.y + to.height / 2, { steps: 12 })
  await page.mouse.move(to.x + to.width / 2, to.y - 6, { steps: 4 })
  await page.mouse.up()
}

test('typing in every one of 41 blocks while offline is in each of them, once', async ({ page }) => {
  test.setTimeout(180000)
  await longPage(page, 40)
  const headings = page.locator('.header-block textarea')

  // The last block is new, and has a new one in it
  await page.getByRole('button', { name: 'Add block' }).last().click()
  await addBlock(page, 'COPY PASTE TEST', 'Team Section')
  const team = page.locator('[data-module-multi="true"]')
  await expect(team).toHaveCount(1)
  await team.locator('.block-plus').last().click()
  await addBlock(page, 'COPY PASTE TEST', /^Team Member\b/)
  const member = team.locator('.block-children [data-uid]').first().locator('.block-vars').getByLabel('Name')
  await expect(member).toBeVisible()
  await syncLV(page)

  await dropConnection(page)
  await headings.evaluateAll(inputs => inputs.forEach((input, n) => {
    input.value = `Offline ${n + 1}`
    input.dispatchEvent(new Event('input', { bubbles: true }))
  }))
  await member.fill('Offline member')

  // The page lets go of a block it has scrolled past, with typing in it
  await headings.nth(20).evaluate(input => input.closest('.entry-block').remove())
  await expect(headings).toHaveCount(39)
  await restoreConnection(page)

  const typed = Array.from({ length: 40 }, (_, n) => `Offline ${n + 1}`)
  await expect(headings).toHaveCount(40)
  await expect.poll(() => values(headings), { timeout: 30000 }).toEqual(typed)
  await expect(member).toHaveValue('Offline member')
  await expect(page.locator('.draft-pending')).toHaveCount(0)
  await expect(page.getByTestId('draft-notice')).toHaveCount(0)

  await save(page)
  await expect(headings).toHaveCount(40, { timeout: 30000 })
  expect(await values(headings)).toEqual(typed)
  await expect(member).toHaveValue('Offline member')
})

test('a row taken out while offline stays out, and typing in another is in that one', async ({ page }) => {
  test.setTimeout(90000)
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client',
      attributes: {
        name: 'Offline rows', slug: 'offline-rows', status: 'draft', language: 'en',
        inline_rows: ['A', 'B', 'C'].map((title, sequence) => ({ title, sequence, status: 'draft' })),
      },
      creator_id: 1, fields: ['id'],
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  await page.goto(`/admin/projects/clients/update/${(await response.json()).id}`)
  await syncLV(page)
  const open = async () => {
    await page.getByRole('button', { name: 'Inline fields' }).click()
    await syncLV(page)
  }
  await open()
  const rows = page.locator('.subform--table .subform-table-body > .subform-entry')
  const titles = rows.locator('input[name$="[title]"]')
  await expect.poll(() => values(titles)).toEqual(['A', 'B', 'C'])

  await dropConnection(page)
  await rows.first().getByRole('button', { name: 'Remove entry' }).click()
  await titles.last().fill('C, offline')
  await restoreConnection(page)

  await expect.poll(() => values(titles), { timeout: 15000 }).toEqual(['B', 'C, offline'])
  await workStored(page)

  await dropConnection(page)
  await dragRow(page, rows.last(), rows.first())
  await expect.poll(() => values(titles)).toEqual(['C, offline', 'B'])
  await restoreConnection(page)
  await workStored(page)
  await expect.poll(() => values(titles)).toEqual(['C, offline', 'B'])
  await save(page)
  await syncLV(page)
  await open()
  await expect.poll(() => values(titles)).toEqual(['C, offline', 'B'])
})

test("a picture dragged in a block's gallery while offline, or taken out of it, is so afterwards", async ({ page }) => {
  await page.request.post('/e2e/setup_fixtures/gallery-repeated-image')
  await routeLiveSocket(page)
  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Repeated gallery', exact: true }).click()
  await syncLV(page)
  const gallery = page.locator('.gallery-block')
  const pictures = gallery.locator('.gallery-object')
  const titles = gallery.locator('.gallery-block-list-title')
  // The block is drawn as a grid each time it is mounted
  const shows = async order => {
    const list = gallery.getByRole('button', { name: 'List', exact: true })
    if ((await list.getAttribute('aria-pressed')) !== 'true') await list.click()
    await expect(titles).toHaveText(order)
  }
  await shows(['First placement', 'Second placement'])

  await dropConnection(page)
  const [from, to] = [await pictures.last().boundingBox(), await pictures.first().boundingBox()]
  await page.mouse.move(from.x + 30, from.y + from.height / 2)
  await page.mouse.down()
  await page.mouse.move(to.x + 30, to.y + to.height / 2, { steps: 12 })
  await page.mouse.move(to.x + 30, to.y + 2, { steps: 4 })
  await page.mouse.up()
  await expect(titles).toHaveText(['Second placement', 'First placement'])
  await restoreConnection(page)
  await workStored(page)
  await shows(['Second placement', 'First placement'])

  await dropConnection(page)
  await pictures.first().getByRole('button', { name: 'Delete' }).click()
  await restoreConnection(page)
  await workStored(page)
  await shows(['First placement'])
  await save(page)
  await syncLV(page)
  await shows(['First placement'])
})

test('typing while offline is in the row its input was in then, not the one that was there before', async ({ page }) => {
  test.setTimeout(90000)
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client',
      attributes: {
        name: 'Moved rows', slug: 'moved-rows', status: 'draft', language: 'en',
        inline_rows: ['A', 'B'].map((title, sequence) => ({ title, sequence, status: 'draft' })),
      },
      creator_id: 1, fields: ['id'],
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  await page.goto(`/admin/projects/clients/update/${(await response.json()).id}`)
  await syncLV(page)
  await page.getByRole('button', { name: 'Inline fields' }).click()
  await syncLV(page)
  const rows = page.locator('.subform--table .subform-table-body > .subform-entry')
  const titles = rows.locator('input[name$="[title]"]')
  await expect.poll(() => values(titles)).toEqual(['A', 'B'])

  await titles.first().fill('A, on')
  await workStored(page)
  await rows.first().hover()
  await rows.first().getByRole('button', { name: 'Insert entry' }).click()
  await expect(titles).toHaveCount(3)
  await syncLV(page)

  await dropConnection(page)
  await titles.first().fill('New, offline')
  await restoreConnection(page)
  await expect.poll(() => values(titles), { timeout: 15000 }).toEqual(['New, offline', 'A, on', 'B'])
  await workStored(page)
})

test("typing in two cards while offline is in each, and the entry's field with the same name in the entry", async ({ page }) => {
  test.setTimeout(90000)
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client',
      attributes: {
        name: 'Offline cards', slug: 'offline-cards', status: 'draft', language: 'en',
        inline_rows: ['a', 'b', 'c'].map((slug, sequence) => ({ title: slug, slug, sequence, status: 'draft' })),
      },
      creator_id: 1, fields: ['id'],
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  await page.goto(`/admin/projects/clients/transformer/${(await response.json()).id}`)
  await syncLV(page)
  const own = page.locator('[name="client[slug]"]')
  const cards = page.locator('[name="transformer_item[slug]"]')
  await expect.poll(() => values(cards)).toEqual(['a', 'b', 'c'])

  // The page hears when a card's typing is stored, as of any other
  await cards.last().fill('c-online')
  await workStored(page)

  await dropConnection(page)
  await cards.nth(0).fill('a-offline')
  await cards.nth(1).fill('b-offline')
  await restoreConnection(page)
  await expect.poll(() => values(cards), { timeout: 15000 }).toEqual(['a-offline', 'b-offline', 'c-online'])
  await expect(own).toHaveValue('offline-cards')
  await workStored(page)

  await dropConnection(page)
  await own.fill('own-offline')
  await cards.nth(1).fill('b-again')
  await restoreConnection(page)
  await expect(own).toHaveValue('own-offline')
  await expect.poll(() => values(cards), { timeout: 15000 }).toEqual(['a-offline', 'b-again', 'c-online'])
  await workStored(page)

  await save(page)
  await syncLV(page)
  await expect(own).toHaveValue('own-offline')
  await expect.poll(() => values(cards)).toEqual(['a-offline', 'b-again', 'c-online'])
})

test("typing in a card after a first save whose answer never came is on offer with the entry's own fields", async ({ page }) => {
  test.setTimeout(90000)
  const socket = await routeLiveSocket(page)
  await page.goto('/admin/projects/clients/create/transformer')
  await syncLV(page)
  const name = page.locator('[name="client[name]"]')
  const cards = page.locator('[name="transformer_item[title]"]')
  await name.fill('Lost client')
  await page.locator('[name="client[slug]"]').fill('lost-client')
  await page.getByRole('button', { name: 'Add row' }).click()
  await expect(cards).toHaveCount(1)
  await cards.fill('Card')
  await workStored(page)

  const written = socket.deafenAfter('b:submit', '/update/')
  await page.keyboard.press('ControlOrMeta+s')
  await written
  await dropConnection(page)
  await name.fill('Lost client, offline')
  await cards.fill('Card, offline')
  await page.locator('[name="transformer_item[slug]"]').fill('card-offline')
  await restoreConnection(page)

  await expect(page).toHaveURL(/\/clients\/update\//, { timeout: 30000 })
  await syncLV(page)
  await expect(page.locator('.draft-pending')).toHaveCount(0)
  // A client is made in another of its forms, which has the offer
  await page.goto(`/admin/projects/clients/transformer/${page.url().split('/').pop()}/created`)
  await syncLV(page)
  await page.getByTestId('draft-notice').getByRole('button', { name: 'Have a look' }).click()
  for (const text of ['Lost client, offline', 'Card, offline', 'card-offline']) {
    await expect(page.getByTestId('draft-panel')).toContainText(text)
  }
})

test("typing in the options of a form's field while offline is in the option it was typed in", async ({ page }) => {
  test.setTimeout(90000)
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Forms.Form',
      attributes: {
        title: 'Offline options', key: 'offline-options', status: 'published', language: 'en',
        fields: [{
          key: 'service', type: 'select', label: 'Service',
          option_values: ['web', 'app'], option_labels: { web: 'Website', app: 'App' },
        }],
      },
      creator_id: 1, fields: ['id'],
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  await page.goto(`/admin/config/forms/update/${(await response.json()).id}`)
  await syncLV(page)
  const open = async () => {
    await page.locator('.var-chip', { hasText: 'service' }).click()
    await expect(options.first()).toBeVisible()
    await syncLV(page)
  }
  const options = page.locator('.form-field-options tbody input')
  await open()
  await expect.poll(() => values(options)).toEqual(['web', 'Website', 'app', 'App'])

  // The option keeps its name while its value is typed
  await options.first().pressSequentially('site', { delay: 60 })
  await workStored(page)
  await expect(page.getByTestId('draft-notice')).toHaveCount(0)

  await dropConnection(page)
  await options.nth(0).fill('site')
  await options.nth(1).fill('Site, offline')
  await options.nth(3).fill('App, offline')
  await restoreConnection(page)
  await workStored(page)
  await expect.poll(() => values(options)).toEqual(['site', 'Site, offline', 'app', 'App, offline'])
  await expect(page.getByTestId('draft-notice')).toHaveCount(0)
})

// The page on a slow connection hasn't drawn that the block is gone
test('what is typed on a slow connection in a block that a colleague has deleted comes back with it', async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 3 } })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()
  const server = await replies(page)
  const headings = on => on.locator('.header-block textarea')
  for (const on of [page, peer]) {
    await on.goto(`/admin/pages/update/${id}`)
    await expect(headings(on)).toHaveCount(3)
    await syncLV(on)
  }

  const typedIn = await headings(page).first().elementHandle()
  await typedIn.focus()
  await syncLV(page)
  server.hold()
  // LiveView's word for a list with two left, in other places
  const deleted = server.received(message => message.includes('"km":true,"kc":2'))
  const actions = peer.locator('.entry-block').first().locator('.block-action-dropdown').first()
  await actions.getByRole('button', { name: 'More actions', exact: true }).click()
  await actions.locator('.block-action-dropdown-content').getByRole('button', { name: 'Delete', exact: true }).click()
  await expect(headings(peer)).toHaveCount(2)
  await deleted

  const sent = server.sent(message => message.includes('Waterfront'))
  await typedIn.fill('Waterfront')
  await sent
  server.release()
  await expect(headings(page)).toHaveCount(2)
  await expect(page.locator('.draft-pending')).toHaveCount(0)
  const notice = page.getByTestId('taken-out')
  await expect(notice).toContainText('Your text is kept.')
  await expect(page.getByTestId('draft-notice')).toHaveCount(0)
  await notice.getByRole('button', { name: 'Put it back', exact: true }).click()
  for (const on of [page, peer]) await expect(headings(on).first()).toHaveValue('Waterfront')
  await expect(page.locator('.draft-recovery-notice')).toHaveCount(0)
})

// The content language is the account's, and each has settings of its own
test('typing while offline on a settings screen is offered in its language, when another tab has switched meanwhile', async ({ page }) => {
  test.setTimeout(90000)
  await routeLiveSocket(page)
  await page.goto('/admin/config/identity')
  await syncLV(page)
  const name = page.locator('[name="identity[name]"]')
  const before = await name.inputValue()
  const switchTo = async (tab, language) => {
    await tab.locator('#content-language-trigger').click()
    await tab.locator('#content-language-options').getByRole('option', { name: new RegExp(`^${language}`) }).click()
    await expect(tab.locator('.workspace-language')).toHaveText(language === 'Norsk' ? 'no' : 'en', { ignoreCase: true })
    await syncLV(tab)
  }

  await dropConnection(page)
  await name.fill('MyApp, offline')
  const other = await page.context().newPage()
  await other.goto('/admin/config/identity')
  await syncLV(other)
  await switchTo(other, 'Norsk')
  await other.close()
  await restoreConnection(page)

  await expect(page.locator('.workspace-language')).toHaveText('no', { ignoreCase: true })
  await expect(name).not.toHaveValue('MyApp, offline')
  await expect(page.locator('.draft-pending')).toHaveCount(0)

  await switchTo(page, 'English')
  await expect(name).toHaveValue(before)
  await page.getByTestId('draft-notice').getByRole('button', { name: 'Have a look' }).click()
  await expect(page.getByTestId('draft-panel')).toContainText('MyApp, offline')
  await page.getByTestId('draft-panel').getByRole('button', { name: 'Bring it back' }).click()
  await expect(name).toHaveValue('MyApp, offline')
})

test("what a colleague types while an editor is offline stays, and the editor's goes in with one click", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  await longPage(page, 6)
  await peer.goto(new URL(page.url()).pathname)
  await syncLV(peer)
  const title = on => on.getByLabel('Title', { exact: true })
  const heading = on => on.locator('.header-block textarea').last()
  const notice = page.getByTestId('typed-over')
  const type = async (on, field, text) => {
    await field(on).click()
    await field(on).fill(text)
  }

  await dropConnection(page)
  await type(page, title, 'By the editor')
  await type(page, heading, 'Heading by the editor')
  await type(peer, title, 'By the colleague')
  await type(peer, heading, 'Heading by the colleague')
  // A block's text that somebody is in follows once they leave it
  await heading(peer).blur()
  await workStored(peer)
  await restoreConnection(page)

  // Also where the editor still has the focus
  await expect(title(page)).toHaveValue('By the colleague')
  await expect(heading(page)).toHaveValue('Heading by the colleague')
  await expect(notice).toContainText(/changed Title and .+ while you were away/)
  await expect(page.locator('.draft-pending')).toHaveCount(0)

  // The notice comes along to the last block, and each name goes to its place
  await expect(heading(page)).toBeInViewport()
  await expect(notice).toBeInViewport()
  await notice.getByRole('link', { name: 'Title' }).click()
  await expect(title(page)).toBeInViewport()

  await notice.getByRole('button', { name: 'Use mine' }).click()
  await expect(notice).toHaveCount(0)
  for (const on of [page, peer]) {
    await expect(title(on)).toHaveValue('By the editor')
    await expect(heading(on)).toHaveValue('Heading by the editor')
  }
})

test("what an editor typed offline over text they had seen goes in, and the colleague's is kept with one click", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  await longPage(page, 1)
  await peer.goto(new URL(page.url()).pathname)
  await syncLV(peer)
  const title = on => on.getByLabel('Title', { exact: true })
  const uri = on => on.getByLabel('URI')
  await title(peer).fill('Seen by the editor')
  await title(peer).blur()
  await expect(title(page)).toHaveValue('Seen by the editor')

  await dropConnection(page)
  await title(page).fill('Typed over it')
  await uri(page).fill('by-the-editor')
  await uri(peer).fill('by-the-colleague')
  await workStored(peer)
  await restoreConnection(page)

  for (const on of [page, peer]) {
    await expect(title(on)).toHaveValue('Typed over it')
    await expect(uri(on)).toHaveValue('by-the-colleague')
  }
  const notice = page.getByTestId('typed-over')
  await expect(notice).toContainText('changed URI while you were away')
  await notice.getByRole('button', { name: 'Keep theirs' }).click()
  await expect(notice).toHaveCount(0)
  await expect(uri(page)).toHaveValue('by-the-colleague')
  await page.getByRole('button', { name: 'Recovery copies' }).click()
  await expect(page.getByTestId('draft-panel')).toContainText('by-the-editor')
})
