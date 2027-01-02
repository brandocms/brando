import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { caretTo, awaitFieldDebounce, syncLV } from '../../utils'

const rows = page => page.locator('[phx-hook="Brando.TransformerFields"]')
const field = (row, name) => row.locator(`[name="transformer_item[${name}]"]`)

async function createClient(page, overrides = {}, layout = 'list') {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'],
      attributes: {
        name: 'Transformer fields', slug: 'transformer-fields', status: 'draft', language: 'en',
        inline_rows: ['First', 'Second'].map((title, sequence) => ({
          title, sequence, status: 'published', aliases: [`${title} one`, `${title} two`],
          label: { en: `${title} label`, no: `${title} merkelapp`, de: `${title} Beschriftung` },
          description: { en: `${title} description`, no: `${title} beskrivelse`, de: `${title} Beschreibung` },
          featured: false, size: 's', kind: 'talk', tags: sequence === 0 ? ['red'] : ['blue'],
          ...overrides,
        })),
      },
    },
  })
  expect(response.ok(), await response.text()).toBe(true)
  const { id } = await response.json()
  const url = `/admin/projects/clients/transformer/${id}${layout === 'grid' ? '/grid' : ''}`
  await page.goto(url)
  await syncLV(page)
  await expect(layout === 'grid' ? page.locator('.layout-grid .transformer-entry') : rows(page)).toHaveCount(2)
  return url
}

async function saveAndReload(page, url) {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
  await page.goto(url)
  await syncLV(page)
  await expect(rows(page)).toHaveCount(2)
}

function editsUntilSave(socket) {
  const edits = []
  const saved = socket.sent(message => {
    const [, , , event, frame] = JSON.parse(message)
    if (event !== 'event') return false
    if (frame.event === 'update_field') edits.push(frame.value)
    return frame.event === 'save_form'
  })
  return { edits, saved }
}

function firstEditReply(socket) {
  return socket.received(socket.replyTo('update_field'))
}

test('a blockless save sends held transformer text before collecting without waiting for a reply', async ({ page }) => {
  const socket = await replies(page)
  await page.clock.install()
  const url = await createClient(page)
  const title = field(rows(page).first(), 'title')
  await expect(title).toHaveAttribute('phx-debounce', '120')
  await title.focus()
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  const order = []
  socket.hold()
  const collecting = socket.sent(message => {
    const [, , , type, frame] = JSON.parse(message)
    if (type !== 'event') return false
    if (frame.event === 'update_field' || frame.event === 'save_form') order.push(frame.event)
    return frame.event === 'save_form'
  })
  await title.fill('Last key before saving')
  await page.keyboard.press('ControlOrMeta+Shift+s')
  await collecting
  expect(order).toEqual(['update_field', 'save_form'])
  socket.release()
  await page.clock.resume()
  await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
  await page.goto(url)
  await syncLV(page)
  await expect(title).toHaveValue('Last key before saving')
})

test('a code editor publishes its transformer field once when the editor loses focus', async ({ page }) => {
  const socket = await replies(page)
  const url = await createClient(page)
  const first = rows(page).first()
  const input = field(first, 'notes')
  await expect(input).toHaveAttribute('phx-debounce', 'blur')
  const { edits, saved } = editsUntilSave(socket)
  await first.locator('.cm-content').click()
  await page.keyboard.type('Unsent code')
  await expect(input).toHaveValue('Unsent code')
  expect(edits).toEqual([])
  await field(first, 'title').focus()
  await expect(first.locator('.code-editor')).toHaveAttribute('data-value', 'Unsent code')
  await page.getByTestId('submit').click()
  await saved
  expect(edits.map(edit => edit.field)).toEqual(['notes'])
  await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
  await page.goto(url)
  await expect(input).toHaveValue('Unsent code')
})

async function openFirstCard(page) {
  const card = page.locator('.transformer-entry').first()
  await card.hover()
  await card.getByRole('button', { name: 'Rediger oppføring' }).click()
}

for (const [name, delay, close] of [['notes', '300', 'button'], ['key', '1000', 'Escape']]) {
  test(`a grid card keeps the code typed just before closing with ${close}`, async ({ page }) => {
    const socket = await replies(page)
    await page.clock.install()
    const url = await createClient(page, {}, 'grid')
    await openFirstCard(page)
    const input = field(rows(page), name)
    await expect(input).toHaveAttribute('phx-debounce', delay)
    const { edits, saved } = editsUntilSave(socket)
    const editor = rows(page).locator('.code-editor').filter({ has: field(page, name) })
    await editor.locator('.cm-content').click()
    // Keep the full delay outstanding until LiveView removes the fields.
    await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
    await page.keyboard.type('Unsent code')
    await expect(input).toHaveValue('Unsent code')
    expect(edits).toEqual([])
    if (close === 'Escape') await page.keyboard.press('Escape')
    else await page.getByRole('button', { name: 'Lukk dialog', exact: true }).click()
    await expect(rows(page)).toHaveCount(0)
    await page.clock.resume()
    await page.getByTestId('submit').click()
    await saved
    expect(edits.map(edit => edit.field)).toEqual([name])
    await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
    await page.goto(url)
    await syncLV(page)
    await openFirstCard(page)
    await expect(input).toHaveValue('Unsent code')
  })
}

for (const [firstText, editNotes, held = true] of [['A', false], ['A', true], ['  ', true], ['A', true, false], ['  ', true, false]]) {
  const normalized = firstText === '  '
  test(`an earlier grid code reply${normalized ? ' for blank code' : ''} preserves typing after ${editNotes ? 'editing' : 'focusing'} another field${held ? '' : ', in a form without a session'}`, async ({ page }) => {
    const socket = await replies(page)
    await page.clock.install()
    const url = await createClient(page, normalized ? { key: 'old' } : {}, 'grid')
    // Its page holds nothing of what is typed
    if (!held) await page.evaluate(() => window.liveSocket.js().removeAttribute(document.querySelector('.brando-form'), 'data-draft-enabled'))
    await openFirstCard(page)
    const input = field(rows(page), 'key')
    await expect(input).toHaveAttribute('phx-debounce', '1000')
    const editor = name => rows(page).locator('.code-editor').filter({ has: field(page, name) })
    const content = editor('key').locator('.cm-content')
    await content.click()
    await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
    const { edits, saved } = editsUntilSave(socket)
    socket.hold()
    const first = firstEditReply(socket)
    if (normalized) await page.keyboard.press('ControlOrMeta+a')
    await page.keyboard.type(firstText)
    await editor('notes').locator('.cm-content').focus()
    await first
    // A second edit holds the first patch behind the same row's newer lock.
    const other = editNotes && firstEditReply(socket)
    if (editNotes) await page.keyboard.type('N')
    await content.focus()
    if (other) await other
    await page.keyboard.press(caretTo.lineEnd)
    await page.keyboard.type('B')
    await expect(input).toHaveValue(firstText + 'B')
    socket.release()
    await expect(editor('key')).toHaveAttribute('data-value', normalized ? '' : firstText)
    await expect(content).toHaveText(firstText + 'B')
    await expect(input).toHaveValue(firstText + 'B')
    await page.keyboard.press(caretTo.lineEnd)
    await page.keyboard.type('C')
    await page.keyboard.press('Escape')
    await expect(rows(page)).toHaveCount(0)
    await page.clock.resume()
    await page.getByTestId('submit').click()
    await saved
    const values = edits.map(edit => new URLSearchParams(edit.params).get(`transformer_item[${edit.field}]`))
    expect(values).toEqual([firstText, ...(editNotes ? ['N'] : []), firstText + 'BC'])
    await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
    await page.goto(url)
    await syncLV(page)
    await openFirstCard(page)
    await expect(input).toHaveValue(firstText + 'BC')
    await expect(content).toHaveText(firstText + 'BC')
    await expect(field(rows(page), 'notes')).toHaveValue(editNotes ? 'N' : '')
  })
}

test('saving before a transformer multi-select reply includes the new tag', async ({ page }) => {
  const socket = await replies(page)
  const url = await createClient(page)
  const first = rows(page).first()
  await first.locator('[data-component=":multi_select"]').getByRole('button', { name: 'Velg', exact: true }).click()
  await syncLV(page)
  const dialog = page.getByRole('dialog', { name: 'Velg alternativer', exact: true })
  socket.hold()
  const picked = socket.received(message => message.includes('b:validate') && message.includes('green'))
  await dialog.getByRole('checkbox', { name: 'Green', exact: true }).click()
  await picked
  const order = []
  const saving = socket.sent(message => {
    const [, , , event, frame] = JSON.parse(message)
    if (event !== 'event') return false
    if (frame.event === 'update_field' || frame.event === 'save_form') order.push(frame.event)
    return frame.event === 'save_form'
  })
  await page.keyboard.press('ControlOrMeta+Shift+s')
  socket.release()
  await saving
  expect(order).toEqual(['update_field', 'save_form'])
  await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
  await page.goto(url)
  await syncLV(page)
  const tags = first.locator('input[name="transformer_item[tags][]"]')
  expect(await tags.evaluateAll(inputs => inputs.map(input => input.value).filter(Boolean))).toEqual(['red', 'green'])
})

// The row of a tag that was just taken out is still there to be clicked
for (const twice of [true, false]) {
  test(`a save between two multi-select replies keeps ${twice ? 'a tag removed twice' : 'both tags'} removed`, async ({ page }) => {
    const socket = await replies(page)
    const url = await createClient(page, { tags: twice ? ['red'] : ['red', 'green'] })
    const first = rows(page).first()
    await first.locator('[data-component=":multi_select"]').getByRole('button', { name: 'Velg', exact: true }).click()
    await syncLV(page)
    const dialog = page.getByRole('dialog', { name: 'Velg alternativer', exact: true })
    const remove = label => dialog.locator(`.multiselect-chosen-row[data-label="${label}"]`)
      .getByRole('button', { name: 'Fjern' })
    const selection = message => message.includes('b:validate')
    const { edits, saved } = editsUntilSave(socket)
    socket.hold()
    const one = socket.received(selection)
    if (twice) await dialog.getByRole('checkbox', { name: 'Red', exact: true }).click()
    else await remove('Red').click()
    await one
    const two = socket.received(socket.replyTo('select_option'))
    await remove(twice ? 'Red' : 'Green').click()
    await two

    // The first patch can remove the button that sent the second click.
    socket.releaseThrough(selection)
    await expect.poll(() => edits.length).toBe(1)
    await page.keyboard.press('ControlOrMeta+Shift+s')
    socket.release()
    await saved
    const values = edits.map(edit => new URLSearchParams(edit.params).getAll('transformer_item[tags][]'))
    expect(values).toEqual(twice ? [['']] : [['green'], ['']])
    await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
    await page.goto(url)
    await syncLV(page)
    await expect(rows(page)).toHaveCount(2)
    const tags = first.locator('input[name="transformer_item[tags][]"]')
    expect(await tags.evaluateAll(inputs => inputs.map(input => input.value).filter(Boolean))).toEqual([])
  })
}

test('a third toggle keeps a tag picked before the first selection reached the transformer', async ({ page }) => {
  const socket = await replies(page)
  const url = await createClient(page)
  const first = rows(page).first()
  await first.locator('[data-component=":multi_select"]').getByRole('button', { name: 'Velg', exact: true }).click()
  await syncLV(page)
  const dialog = page.getByRole('dialog', { name: 'Velg alternativer', exact: true })
  const selection = message => message.includes('b:validate')
  const toggle = async name => {
    const picked = socket.received(selection)
    await dialog.getByRole('checkbox', { name, exact: true }).click()
    await picked
  }
  const { edits, saved } = editsUntilSave(socket)
  socket.hold()
  await toggle('Green')
  await toggle('Blue')
  // The transformer now receives Red and Green, while the picker already has Blue.
  const edited = firstEditReply(socket)
  socket.releaseThrough(selection)
  await edited
  await toggle('Red')
  await page.keyboard.press('ControlOrMeta+Shift+s')
  socket.release()
  await saved
  const values = edits.map(edit => new URLSearchParams(edit.params).getAll('transformer_item[tags][]'))
  expect(values).toEqual([['red', 'green'], ['red', 'green', 'blue'], ['green', 'blue']])
  await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
  await page.goto(url)
  await syncLV(page)
  await expect(rows(page)).toHaveCount(2)
  const tags = first.locator('input[name="transformer_item[tags][]"]')
  expect(await tags.evaluateAll(inputs => inputs.map(input => input.value).filter(Boolean))).toEqual(['green', 'blue'])
})

test('transformer translations survive unrelated edits, an immediate save and reload in separate rows', async ({ page }) => {
  const url = await createClient(page)
  const first = rows(page).nth(0)
  const second = rows(page).nth(1)

  await field(first, 'label][en').fill('Edited first label')
  await first.locator('.i18n-text').getByRole('tab', { name: 'no', exact: true }).click()
  await field(first, 'label][no').fill('Ny merkelapp')
  await field(second, 'description][en').fill('Edited second\ndescription')
  await page.locator('input[name="client[name]"]').fill('Unrelated client edit')
  await field(second, 'title').fill('Edited second title')
  // Save inside the hook's debounce: all pending row/field values must go first.
  await saveAndReload(page, url)

  await expect(field(first, 'label][en')).toHaveValue('Edited first label')
  await expect(field(first, 'label][no')).toHaveValue('Ny merkelapp')
  await expect(field(first, 'label][de')).toHaveValue('First Beschriftung')
  await expect(field(first, 'description][en')).toHaveValue('First description')
  await expect(field(second, 'label][en')).toHaveValue('Second label')
  await expect(field(second, 'description][en')).toHaveValue('Edited second\ndescription')
  await expect(field(second, 'description][no')).toHaveValue('Second beskrivelse')
  await expect(field(second, 'description][de')).toHaveValue('Second Beschreibung')
  await expect(field(second, 'title')).toHaveValue('Edited second title')
  await expect(page.locator('input[name="client[name]"]')).toHaveValue('Unrelated client edit')

  await field(first, 'label][en').fill('')
  await field(second, 'description][en').fill('')
  await saveAndReload(page, url)
  await expect(field(first, 'label][en')).toHaveValue('')
  await expect(field(first, 'label][no')).toHaveValue('Ny merkelapp')
  await expect(field(first, 'label][de')).toHaveValue('First Beschriftung')
  await expect(field(second, 'description][en')).toHaveValue('')
  await expect(field(second, 'description][no')).toHaveValue('Second beskrivelse')
})

test('simple transformer controls still save to their own row', async ({ page }) => {
  const url = await createClient(page)
  const first = rows(page).nth(0)
  const second = rows(page).nth(1)
  await first.getByRole('checkbox').focus()
  await first.getByRole('checkbox').press('Space')
  await second.getByRole('radio', { name: 'M', exact: true }).check()
  await first.locator('[data-component=":select"]').getByRole('button', { name: 'Velg', exact: true }).click()
  await page.getByRole('dialog').getByRole('button', { name: 'Exhibition', exact: true }).click()
  await field(first, 'title').fill('Edited plain title')
  await saveAndReload(page, url)
  await expect(field(first, 'title')).toHaveValue('Edited plain title')
  await expect(first.getByRole('checkbox')).toBeChecked()
  await expect(second.getByRole('checkbox')).not.toBeChecked()
  await expect(field(first, 'kind')).toHaveValue('exhibition')
  await expect(field(second, 'kind')).toHaveValue('talk')
  await expect(second.getByRole('radio', { name: 'M', exact: true })).toBeChecked()
  await first.getByRole('checkbox').focus()
  await first.getByRole('checkbox').press('Space')
  await saveAndReload(page, url)
  await expect(first.getByRole('checkbox')).not.toBeChecked()
})

test('transformer array selection survives a newer filter validation locking the form', async ({ page }) => {
  let hold = false
  const held = []
  const validations = []
  const updates = []
  let selectionRef
  let deliver
  const isReply = (message, ref) => {
    const [, replyRef, , event] = JSON.parse(message)
    return replyRef === ref && event === 'phx_reply'
  }
  await page.routeWebSocket('**/live/websocket*', socket => {
    const server = socket.connectToServer()
    socket.onMessage(message => {
      const [, ref, , event, payload] = JSON.parse(message)
      if (hold && event === 'event') {
        if (payload.event === 'validate') validations.push(ref)
        if (payload.event === 'select_option') selectionRef = ref
        if (payload.event === 'update_field' && payload.value.field === 'tags') updates.push(payload.value)
      }
      server.send(message)
    })
    server.onMessage(message => {
      if (hold) held.push(message)
      else socket.send(message)
    })
    deliver = ref => {
      while (held.length) {
        const message = held.shift()
        socket.send(message)
        if (isReply(message, ref)) break
      }
    }
  })
  const url = await createClient(page)
  const first = rows(page).nth(0)
  await first.locator('[data-component=":multi_select"]').getByRole('button', { name: 'Velg', exact: true }).click()
  await syncLV(page)
  const dialog = page.getByRole('dialog', { name: 'Velg alternativer', exact: true })
  const filter = dialog.locator('input[name="select-modal-search"]')
  hold = true
  await filter.fill('G')
  await expect.poll(() => validations.length).toBe(1)
  await expect.poll(() => held.some(message => isReply(message, validations[0]))).toBe(true)
  await dialog.getByRole('checkbox', { name: 'Green', exact: true }).click()
  await expect.poll(() => held.some(message => isReply(message, selectionRef))).toBe(true)
  await filter.pressSequentially('r')
  await expect.poll(() => validations.length).toBe(2)
  await expect.poll(() => held.some(message => isReply(message, validations[1]))).toBe(true)

  // Deliver through the selection reply in wire order, keeping the newer
  // validation outstanding. LiveView patches a locked clone of the form but
  // dispatches b:validate immediately, while the visible inputs still say red.
  deliver(selectionRef)
  await expect(page.locator('form.main-form')).toHaveAttribute('data-phx-ref-lock', /.+/)
  await expect.poll(() => updates.length).toBe(1)
  hold = false
  deliver()
  await syncLV(page)
  await dialog.getByRole('button', { name: 'Lukk dialog', exact: true }).click()
  await saveAndReload(page, url)
  const tags = row => row.locator('input[name="transformer_item[tags][]"]')
  await expect.poll(() => tags(first).evaluateAll(inputs => inputs.map(input => input.value).filter(Boolean))).toEqual(['red', 'green'])
  await expect.poll(() => tags(rows(page).nth(1)).evaluateAll(inputs => inputs.map(input => input.value).filter(Boolean))).toEqual(['blue'])
  expect(new URLSearchParams(updates[0].params).getAll('transformer_item[tags][]')).toEqual(['red', 'green'])
})

test('an earlier transformer reply cannot restore a removed string list member before the next keystroke', async ({ page }) => {
  await page.clock.install()
  let hold = false
  const held = []
  let release
  let editRef
  let editReplyHeld = false
  await page.routeWebSocket('**/live/websocket*', socket => {
    const server = socket.connectToServer()
    socket.onMessage(message => {
      const [, ref, , event, payload] = JSON.parse(message)
      if (hold && event === 'event' && payload.event === 'update_field' && payload.value.field === 'aliases') {
        editRef ??= ref
      }
      server.send(message)
    })
    server.onMessage(message => {
      if (hold) {
        held.push(message)
        const [, ref, , event] = JSON.parse(message)
        if (ref === editRef && event === 'phx_reply') editReplyHeld = true
      } else socket.send(message)
    })
    release = () => {
      hold = false
      for (const message of held.splice(0)) socket.send(message)
    }
  })
  const url = await createClient(page, { aliases: ['a', 'b', 'c'] })
  const first = rows(page).nth(0)
  const aliases = first.locator('input[name="transformer_item[aliases][]"]')
  hold = true
  await aliases.first().fill('edited a')
  // Wait for the debounced edit's actual reply before deleting b. Releasing
  // it inside the removal's debounce could restore b's old row while
  // LiveView preserved the focused c, yielding [edited a, c, c, empty].
  await expect.poll(() => editReplyHeld).toBe(true)
  // Freeze the remaining debounce window, so even a slow CI worker delivers
  // the old reply and types the next key before a debounced removal can send.
  await page.clock.pauseAt(Date.now() + 100)
  await first.getByRole('button', { name: 'Fjern rad', exact: true }).nth(1).click()
  release()
  await expect(first).not.toHaveAttribute('data-phx-ref-lock', /.+/)
  await aliases.nth(1).press('ArrowRight')
  await aliases.nth(1).pressSequentially('z')
  await page.clock.resume()
  await saveAndReload(page, url)
  await expect.poll(() => aliases.evaluateAll(inputs => inputs.map(input => input.value))).toEqual(['edited a', 'cz', ''])
})

// The transformer renders its rows from the saved list, without the blank
// one, so an insert sends nothing until something is typed in it
test('a transformer string list row inserted above a value keeps every value through typing and saving', async ({ page }) => {
  const url = await createClient(page)
  const first = rows(page).nth(0)
  const aliases = first.locator('input[name="transformer_item[aliases][]"]')
  const aliasValues = () => aliases.evaluateAll(inputs => inputs.map(input => input.value))

  await first.locator('.string-list-row').nth(1).hover()
  await first.locator('.string-list-row').nth(1).locator('.string-list-insert').click()
  await expect(aliases.nth(1)).toBeFocused()

  // Past the inputs' debounce: nothing may render over the shifted rows
  await awaitFieldDebounce(page)
  await expect.poll(aliasValues).toEqual(['First one', '', 'First two', ''])

  await page.keyboard.type('First between')
  await awaitFieldDebounce(page)
  await expect.poll(aliasValues).toEqual(['First one', 'First between', 'First two', ''])

  await saveAndReload(page, url)
  await expect.poll(aliasValues).toEqual(['First one', 'First between', 'First two', ''])
})

// A card's texts aren't locked while a colleague is in them: what is typed over theirs
// without having been seen isn't stored, and is kept apart
const notice = page => page.getByTestId('typed-over')

for (const [name, was] of [['title', 'First'], ['label][en', 'First label'], ['phone', '55 55 55 55']]) {
  test(`two in the ${name.split(']')[0]} of one card both see what is stored when they have left it`, async ({ page: ann, secondUserPage: bo }) => {
    const socket = await replies(bo)
    const url = await createClient(ann, { phone: '55 55 55 55' })
    await bo.goto(url)
    await syncLV(bo)
    const [anns, bos] = [ann, bo].map(page => field(rows(page).first(), name))
    for (const input of [anns, bos]) await input.click()
    // His page hasn't drawn hers when he types
    socket.hold()
    const told = socket.received(message => message.includes(`${was} by Ann`))
    await anns.press(caretTo.lineEnd)
    await ann.keyboard.type(' by Ann')
    await told
    await bos.fill(`${was} by Bo`)
    socket.release()
    await expect(notice(bo)).toBeVisible()
    await expect(bos).toBeFocused()
    await expect(bos).toHaveValue(`${was} by Bo`)

    for (const input of [anns, bos]) await input.blur()
    for (const input of [anns, bos]) await expect(input).toHaveValue(`${was} by Ann`)
    await saveAndReload(bo, url)
    await ann.reload()
    await syncLV(ann)
    for (const input of [anns, bos]) await expect(input).toHaveValue(`${was} by Ann`)
  })
}

// It is held until the editor is left, and a colleague's is shown in it after that
test('code in a card that a colleague has changed meanwhile is offered as it was typed', async ({ page: ann, secondUserPage: bo }) => {
  const frames = await replies(bo)
  const url = await createClient(ann)
  await bo.goto(url)
  await syncLV(bo)
  const code = page => rows(page).first().locator('.code-editor').filter({ has: field(page, 'notes') })
  await code(bo).locator('.cm-content').click()
  await bo.keyboard.type('Code by Bo')
  await code(ann).locator('.cm-content').click()
  const told = frames.received(message => message.includes('Code by Ann'))
  await ann.keyboard.type('Code by Ann')
  await field(rows(ann).first(), 'title').focus()
  await told
  await syncLV(bo)
  await expect(code(bo).locator('.cm-content')).toHaveText('Code by Bo')

  await field(rows(bo).first(), 'title').focus()
  await expect(code(bo).locator('.cm-content')).toHaveText('Code by Ann')
  await notice(bo).getByRole('button', { name: 'Use mine' }).click()
  for (const page of [ann, bo]) await expect(code(page).locator('.cm-content')).toHaveText('Code by Bo')
})

// LiveView draws in a copy of a form that waits for an answer, and then the form from that
test('a letter that was deleted again in a card stays deleted when the form gets its answer', async ({ page: ann, secondUserPage: bo }) => {
  const socket = await replies(ann)
  await ann.clock.install()
  const url = await createClient(ann)
  await bo.goto(url)
  await syncLV(bo)
  const title = field(rows(ann).first(), 'title')
  const other = page => field(rows(page).nth(1), 'title')

  socket.hold()
  const isBos = message => message.includes('by Bo')
  const told = socket.received(isBos)
  await other(bo).fill('Second by Bo')
  await told
  const answered = socket.received(socket.replyTo('validate'))
  await ann.locator('[name="client[name]"]').fill('By Ann')
  await answered
  await title.click()
  await title.press(caretTo.lineEnd)
  await ann.clock.pauseAt(await ann.evaluate(() => Date.now() + 500))
  await ann.keyboard.type('x')
  socket.releaseThrough(isBos)
  await ann.keyboard.press('Backspace')
  socket.release()
  await expect(other(ann)).toHaveValue('Second by Bo')

  await ann.clock.resume()
  await awaitFieldDebounce(ann)
  await expect(ann.locator('[phx-hook="Brando.Form"]')).not.toHaveClass(/draft-pending/)
  await title.blur()
  await expect(title).toHaveValue('First')
})
