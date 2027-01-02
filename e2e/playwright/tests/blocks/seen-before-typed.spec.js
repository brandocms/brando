import { test, expect } from '../../test-support/setupAuth'
import { caretTo, syncLV, entrySaved, workStored, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'
import { replies } from '../../test-support/latency'

// Two editors in one text of a block, each with the cursor in it. One who hasn't typed in it
// sees what the other writes there. One who has goes on with their own text until they leave
// it: what they type over the other's is kept apart and offered, and the other's stays.

const notice = page => page.getByTestId('typed-over')
const title = page => page.getByLabel('Title', { exact: true })

const texts = {
  'a heading': {
    modules: [],
    text: async page => page.locator('.header-block textarea').first(),
  },
  'rich text': {
    modules: ['Rich Text Article'],
    text: async page => {
      const text = page.locator('.entry-block').nth(1).locator('[data-tiptap-type="block"]')
      await text.locator('.tiptap-activate').click()
      return text.locator('.ProseMirror')
    },
    shows: (text, value) => expect(text).toHaveText(value),
  },
}

const create = async (page, modules) => {
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 1, modules } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return `/admin/pages/update/${(await response.json()).id}`
}

// Waits until the server has sent `text` to one of the pages
const hearing = (...pages) => {
  const heard = []
  for (const on of pages) {
    on.on('websocket', socket => socket.on('framereceived', ({ payload }) => heard.push([on, String(payload)])))
  }
  return (on, text) => expect.poll(() => heard.some(([by, said]) => by === on && said.includes(text))).toBe(true)
}

// ProseMirror sets its caret once more just after it has got the focus, and End pressed by
// then can be lost to that
const toEnd = async text => {
  await text.focus()
  if (!await text.evaluate(el => el.editor?.commands.focus('end'))) await text.press(caretTo.end)
}

// What is typed waits for a pause that doesn't come, until its editor leaves the text or
// something else sends it
const hold = text => text.evaluate(el => (el.closest('[phx-hook="Brando.TipTap"]')?.querySelector('.tiptap-text') ?? el.closest('.code-editor')?.querySelector('textarea') ?? el)
  .setAttribute('phx-debounce', '600000'))

const contentOf = async text => (await text.inputValue().catch(() => text.textContent())) ?? ''

for (const [name, { modules, text, shows = (text, value) => expect(text).toHaveValue(value) }] of Object.entries(texts)) {
  test(`${name} a colleague has changed meanwhile isn't typed over`, async ({ page, secondUserPage: peer }) => {
    test.setTimeout(90000)
    const url = await create(page, modules)
    for (const on of [page, peer]) await on.clock.install()
    const hears = hearing(page, peer)
    for (const on of [page, peer]) {
      await on.goto(url)
      await syncLV(on)
    }
    const [mine, theirs] = [await text(page), await text(peer)]
    for (const its of [mine, theirs]) {
      await its.click()
      await toEnd(its)
    }
    let before = await contentOf(mine)

    // I see it, as I haven't typed in there, and my cursor stays
    await peer.keyboard.type(' First.')
    before += ' First.'
    await shows(mine, before)

    // They don't, as they have
    await mine.press(caretTo.end)
    await page.keyboard.type(' Mine.')
    await hears(peer, 'Mine.')
    await syncLV(peer)
    await peer.keyboard.type(' Theirs.')
    await expect(notice(peer)).toContainText('changed this text while you were writing in it')
    await shows(theirs, `${before} Theirs.`)
    await expect(notice(page)).toHaveCount(0)

    // All that they type on goes the same way, once they pause, and they see mine as they leave
    await peer.keyboard.type(' More.')
    await title(peer).focus()
    await shows(theirs, `${before} Mine.`)

    const saved = entrySaved(peer)
    await peer.keyboard.press('ControlOrMeta+s')
    await saved
    await shows(mine, `${before} Mine.`)
    await expect(notice(peer)).toHaveCount(1)

    await notice(peer).getByRole('button', { name: 'Use mine' }).click()
    await shows(theirs, `${before} Theirs. More.`)

    // And the other way round: I'm still in it. What I typed last is long ago
    await hears(page, 'Theirs. More.')
    await syncLV(page)
    await page.clock.fastForward(5000)
    await page.keyboard.type(' On.')
    await expect(notice(page)).toContainText('changed this text while you were writing in it')
    await title(page).focus()
    await shows(mine, `${before} Theirs. More.`)
    await shows(theirs, `${before} Theirs. More.`)
  })

  // LiveView draws a page that is back with what was saved, before what its editor has typed
  test(`${name} with unsaved typing comes back from a lost connection with its cursor`, async ({ page }) => {
    await routeLiveSocket(page)
    await page.goto(await create(page, modules))
    await syncLV(page)
    const mine = await text(page)
    await mine.click()
    await toEnd(mine)
    const before = await contentOf(mine)
    await page.keyboard.type(' type')
    await workStored(page)
    await page.keyboard.press('ArrowLeft')

    await dropConnection(page)
    const back = page.evaluate(() => new Promise(resolve => {
      window.addEventListener('phx:b:recovery', ({ detail }) => { if (detail.stored) resolve() })
    }))
    await restoreConnection(page)
    await back
    await syncLV(page)
    await page.keyboard.type('X')
    await shows(mine, `${before} typXe`)
  })
}

// The block is drawn with the picture, and LiveView sends the text once more as its editor
// leaves it
test("a text that was kept apart stays out when a picture is picked beside it", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  const url = await create(page, ['Image and File Vars'])
  const hears = hearing(peer)
  for (const on of [page, peer]) {
    await on.goto(url)
    await syncLV(on)
  }
  const block = on => on.locator('.entry-block').nth(1)
  const [mine, theirs] = [page, peer].map(on => block(on).getByLabel('Notes', { exact: true }))
  await theirs.fill('By them')
  await expect(mine).toHaveValue('By them')
  await mine.fill('By them and me')
  await hears(peer, 'By them and me')
  await syncLV(peer)
  await theirs.press(caretTo.end)
  await peer.keyboard.type(' too')
  await expect(notice(peer)).toContainText('changed this text while you were writing in it')

  const picture = on => block(on).locator('.media-field[data-kind="block_var"][id$="-image-media"]')
  await picture(page).locator('input[type="file"]').setInputFiles('./fixtures/image.jpg')
  await expect(picture(peer).locator('img')).toBeVisible({ timeout: 30000 })
  await syncLV(peer)
  await expect(theirs).toHaveValue('By them too')
  await title(peer).focus()
  await expect(theirs).toHaveValue('By them and me')
  const saved = entrySaved(peer)
  await peer.keyboard.press('ControlOrMeta+s')
  await saved
  await expect(theirs).toHaveValue('By them and me')
  await expect(mine).toHaveValue('By them and me')
})

// Each push for the picture has the block's whole form, and the text with it
test("a text that is typed beside a picture that arrives isn't sent over a colleague's", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  const url = await create(page, ['Image and File Vars'])
  const hears = hearing(peer)
  for (const on of [page, peer]) {
    await on.goto(url)
    await syncLV(on)
  }
  const block = on => on.locator('.entry-block').nth(1)
  const [mine, theirs] = [page, peer].map(on => block(on).getByLabel('Notes', { exact: true }))
  const picture = block(peer).locator('.media-field[data-kind="block_var"][id$="-image-media"]')
  await hold(theirs)
  await theirs.fill('By them')
  await mine.fill('By me')
  await hears(peer, 'By me')
  await syncLV(peer)
  await expect(theirs).toBeFocused()
  await picture.locator('input[type="file"]').setInputFiles('./fixtures/image.jpg')
  await expect(picture.locator('img')).toBeVisible({ timeout: 30000 })
  await expect(notice(peer)).toContainText('changed this text while you were writing in it')
  await expect(theirs).toHaveValue('By them')
  await expect(mine).toHaveValue('By me')
  await title(peer).focus()
  await expect(theirs).toHaveValue('By me')
})

test("the toolbar of a rich text and the dialog for its links aren't out of it", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  const url = await create(page, ['Rich Text Article'])
  const hears = hearing(peer)
  const editor = on => on.locator('.entry-block').nth(1).locator('.block-vars [phx-hook="Brando.TipTap"]')
  for (const on of [page, peer]) {
    await on.goto(url)
    await syncLV(on)
    await editor(on).locator('.tiptap-activate').click()
  }
  const [mine, theirs] = [page, peer].map(on => editor(on).locator('.ProseMirror'))
  await toEnd(theirs)
  const before = await contentOf(mine)
  await peer.keyboard.type(' Theirs.')
  await expect(mine).toHaveText(`${before} Theirs.`)
  await toEnd(mine)
  await page.keyboard.type(' Mine.')
  await hears(peer, 'Mine.')
  await syncLV(peer)

  await editor(peer).getByRole('button', { name: 'Bold', exact: true }).click()
  await expect(theirs).toBeFocused()
  await expect(theirs).toHaveText(`${before} Theirs.`)
  await editor(peer).getByRole('button', { name: 'Link', exact: true }).click()
  const dialog = peer.locator('#tiptap-link-dialog')
  await dialog.getByLabel('Destination', { exact: true }).click()
  await dialog.getByRole('button', { name: 'Cancel', exact: true }).click()
  await expect(theirs).toBeFocused()
  await expect(theirs).toHaveText(`${before} Theirs.`)

  await title(peer).focus()
  await expect(theirs).toHaveText(`${before} Theirs. Mine.`)
  await expect(notice(peer)).toHaveCount(0)
})

// It has a popover, which sends its text when it is closed
test("a picture's text that a colleague has written meanwhile isn't written over", async ({ page, secondUserPage: peer }) => {
  test.setTimeout(90000)
  const url = await create(page, ['Gallery with Controls'])
  for (const on of [page, peer]) {
    await on.goto(url)
    await syncLV(on)
  }
  const gallery = on => on.locator('.gallery-block')
  const alt = on => gallery(on).locator('textarea.gallery-text-editor-input')
  const open = async on => {
    await gallery(on).locator('.gallery-tile-icon[phx-click*=alt]').click()
    await expect(alt(on)).toBeFocused()
  }
  const close = async on => {
    await on.keyboard.press('Enter')
    await expect(alt(on)).toHaveCount(0)
  }
  await gallery(page).locator('.file-input').setInputFiles('./fixtures/image.jpg')
  for (const on of [page, peer]) {
    await expect(gallery(on).locator('.gallery-tile-square img')).toBeVisible({ timeout: 30000 })
    await syncLV(on)
    await open(on)
  }

  await page.keyboard.type('Mine')
  await close(page)
  await expect(gallery(peer).locator('.gallery-object input[name$="[alt]"]').first()).toHaveValue('Mine')
  await peer.keyboard.type('Theirs')
  await close(peer)
  await expect(notice(peer)).toContainText('changed this text while you were writing in it')
  for (const on of [page, peer]) {
    await open(on)
    await expect(alt(on)).toHaveValue('Mine')
    await close(on)
  }
  await notice(peer).getByRole('button', { name: 'Use mine' }).click()
  await expect(gallery(page).locator('.gallery-object input[name$="[alt]"]').first()).toHaveValue('Theirs')
})

// A field of the entry that a colleague is in can't be clicked in, but the keyboard gets there
const openClient = async (...pages) => {
  const inline_rows = ['First', 'Second'].map((title, sequence) => ({ title, slug: title.toLowerCase(), sequence, status: 'published' }))
  const attributes = { name: 'MyApp', slug: 'my-app', status: 'draft', language: 'en', inline_rows }
  const response = await pages[0].request.post('/__e2e/db/factory', { data: { schema: 'E2eProject.Projects.Client', attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()
  for (const page of pages) {
    await page.goto(`/admin/projects/clients/update/${id}`)
    await syncLV(page)
  }
}

const clientName = page => page.locator('input[name="client[name]"]')
const inlineRows = page => page.locator('#client_inline_rows-sortable > .subform-entry')
const rowTitle = (page, n) => inlineRows(page).nth(n).locator('input[name$="[title]"]')

for (const [name, text] of [
  ['the entry', clientName],
  ['a row', page => rowTitle(page, 1)],
]) {
  test(`an input of ${name} that is typed in goes on showing that until its editor leaves it`, async ({ page, secondUserPage: peer }) => {
    const hears = hearing(page)
    await openClient(page, peer)
    if (name === 'a row') for (const on of [page, peer]) await on.getByRole('button', { name: 'Inline fields' }).click()
    const [mine, theirs] = [text(page), text(peer)]
    for (const its of [theirs, mine]) await its.focus()

    // I haven't typed, and see theirs
    await theirs.fill('By them')
    await expect(mine).toHaveValue('By them')
    await expect(mine).toBeFocused()
    await theirs.blur()

    await mine.press(caretTo.end)
    await page.keyboard.type(', and me')
    await workStored(page)
    await expect(theirs).toHaveValue('By them, and me')
    await theirs.fill('By them alone')
    await hears(page, 'By them alone')
    await syncLV(page)
    await expect(mine).toHaveValue('By them, and me')
    await expect(mine).toBeFocused()

    await mine.blur()
    await expect(mine).toHaveValue('By them alone')
    await expect(theirs).toHaveValue('By them alone')
  })
}

const introductions = async (...pages) => {
  const fixture = async (schema, attributes) => {
    const response = await pages[0].request.post('/__e2e/db/factory', { data: {
      schema: `E2eProject.Projects.${schema}`, creator_id: 1, fields: ['id'], attributes: { slug: 'my-app', status: 'draft', language: 'en', ...attributes },
    } })
    expect(response.ok(), await response.text()).toBeTruthy()
    return (await response.json()).id
  }
  const id = await fixture('Project', { title: 'MyApp', introduction: '<p>One</p>', client_id: await fixture('Client', { name: 'MyApp' }) })
  for (const on of pages) {
    await on.goto(`/admin/projects/projects/update/${id}`)
    await syncLV(on)
  }
  return { id, texts: pages.map(on => on.locator('[data-footnote-field="introduction"] .tiptap[contenteditable=true]')) }
}

// It has footnotes, and is sent whole as it is left
test("a rich text one has only been in isn't sent over a colleague's", async ({ page, secondUserPage: peer }) => {
  const socket = await replies(peer)
  const { texts: [mine, theirs] } = await introductions(page, peer)
  const told = socket.received(message => message.includes('One, by me'))
  socket.hold()
  // My page hasn't heard that they are in it
  await toEnd(mine)
  await page.keyboard.type(', by me')
  await theirs.focus()
  await told
  await title(peer).focus()
  await expect(theirs).toHaveText('One')
  await title(page).focus()
  socket.release()
  await expect(theirs).toHaveText('One, by me')
  await workStored(page)
  await expect(mine).toHaveText('One, by me')
})

for (const [name, text] of [['', 'One, by me'], [', also of one that came after it', 'One, as it was']]) {
  test(`a rich text of the entry that was kept apart gives way to a colleague's when its editor leaves it${name}`, async ({ page, secondUserPage: peer }) => {
    const socket = await replies(peer)
    const { id, texts: [mine, theirs] } = await introductions(page, peer)
    // Their page hasn't drawn mine when they type
    const told = socket.received(message => message.includes('One, by me'))
    socket.hold()
    await toEnd(mine)
    await page.keyboard.type(', by me')
    await told
    // The field is mine for as long as I am in it
    await title(page).focus()
    await toEnd(theirs)
    await peer.keyboard.type(', by them')
    socket.release()
    await expect(notice(peer)).toContainText('changed this text while you were writing in it')

    if (name) {
      const saved = entrySaved(page)
      await page.keyboard.press('ControlOrMeta+s')
      await saved
      const restored = socket.received(message => message.includes(text))
      const response = await page.request.post('/e2e/collaborative-text/restore', { data: { id, introduction: `<p>${text}</p>` } })
      expect(response.ok(), await response.text()).toBeTruthy()
      await restored
      await syncLV(peer)
    }
    await expect(theirs).toHaveText('One, by them')
    await title(peer).focus()
    for (const its of [mine, theirs]) await expect(its).toHaveText(text)
  })
}

test("a colleague's text reaches the input of a row one is in, wherever the row is by then", async ({ page, secondUserPage: peer }) => {
  await openClient(page, peer)
  for (const on of [page, peer]) await on.getByRole('button', { name: 'Inline fields' }).click()
  const mine = rowTitle(page, 1)
  await mine.focus()
  await rowTitle(peer, 1).fill('Second by them')
  await expect(mine).toHaveValue('Second by them')

  await inlineRows(peer).first().locator('.subform-delete').click()
  await expect(inlineRows(page)).toHaveCount(1)
  await expect(rowTitle(page, 0)).toBeFocused()
  await rowTitle(peer, 0).fill('Second, and on')
  await expect(rowTitle(page, 0)).toHaveValue('Second, and on')
  await expect(rowTitle(page, 0)).toBeFocused()
})

test("what is typed in a row that moves up meanwhile isn't sent over a colleague's", async ({ page, secondUserPage: peer }) => {
  const hears = hearing(page)
  await openClient(page, peer)
  for (const on of [page, peer]) await on.getByRole('button', { name: 'Inline fields' }).click()
  const mine = rowTitle(page, 1)
  await mine.focus()
  await hold(mine)
  await page.keyboard.press(caretTo.end)
  await page.keyboard.type(', by me')
  await rowTitle(peer, 1).fill('Second by them')
  await hears(page, 'Second by them')
  await inlineRows(peer).first().locator('.subform-delete').click()
  await expect(inlineRows(page)).toHaveCount(1)
  await expect(rowTitle(page, 0)).toHaveValue('Second, by me')
  await rowTitle(page, 0).blur()
  await expect(notice(page)).toContainText('changed this text while you were writing in it')
  for (const on of [page, peer]) await expect(rowTitle(on, 0)).toHaveValue('Second by them')
})

// Its textarea hasn't the focus, and is drawn with the colleague's
test("code that is typed on in while a colleague's comes isn't sent over that", async ({ page, secondUserPage: peer }) => {
  const response = await page.request.post('/__e2e/db/factory', { data: {
    schema: 'Brando.Pages.Fragment', creator_id: 1, fields: ['id'],
    attributes: { title: 'MyApp', parent_key: 'my-app', key: 'map', language: 'en', status: 'published', wrapper: 'The harbour' },
  } })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()
  const hears = hearing(page)
  for (const on of [page, peer]) {
    await on.goto(`/admin/pages/fragments/update/${id}`)
    await syncLV(on)
    await on.getByRole('button', { name: 'Advanced', exact: true }).click()
  }
  const [mine, theirs] = [page, peer].map(on => on.locator('.code-editor .cm-content'))
  for (const its of [mine, theirs]) await its.click()
  await hold(mine)
  await page.keyboard.press(caretTo.end)
  await page.keyboard.type(', by me')
  await peer.keyboard.press(caretTo.end)
  await peer.keyboard.type(', by them')
  await hears(page, 'by them')
  await syncLV(page)
  await page.keyboard.type(', and on')
  await title(page).focus()
  await expect(notice(page)).toContainText('changed this text while you were writing in it')
  for (const its of [mine, theirs]) await expect(its).toHaveText('The harbour, by them')
})
