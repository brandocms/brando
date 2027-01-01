import { test, expect } from '../../test-support/setupAuth'
import { dropConnection, restoreConnection, routeLiveSocket, syncLV } from '../../utils'

// A long entry opens with its first blocks, and its page asks for the others a few at a
// time (`BlockField`, "Drawn in turn"). What the server makes of it is in
// blocks_in_turn_test.exs, and going to a block that waits in visit-block.spec.js.
test.describe('A long entry', () => {
  const waiting = page => page.locator('[data-block-waits]')
  const text = page => page.locator('.entry-block').first().locator('textarea, input[type="text"]').first()

  // The page's questions for more blocks go no further until `let go`
  const holdQuestions = async page => {
    const held = []
    let hold = true
    await page.routeWebSocket('**/live/websocket*', socket => {
      const server = socket.connectToServer()
      socket.onMessage(message => hold && String(message).includes('"more_blocks"') ? held.push(() => server.send(message)) : server.send(message))
    })
    return { held, letGo: () => { hold = false; held.splice(0).forEach(send => send()) } }
  }

  const makeLong = async page =>
    expect((await page.request.post('/e2e/setup_fixtures/long-linked-preview')).ok()).toBeTruthy()

  const open = async page => {
    await makeLong(page)
    const questions = await holdQuestions(page)
    await page.goto('/admin/pages/update/1')
    await expect(text(page)).toBeVisible()
    await expect.poll(() => questions.held.length).toBe(1)
    await expect(waiting(page)).not.toHaveCount(0)
    return questions
  }

  test('leaves the caret where it is while the rest comes', async ({ page }) => {
    const { letGo } = await open(page)
    await text(page).fill('John Doe')
    await text(page).evaluate(input => input.setSelectionRange(4, 4))
    const top = await text(page).evaluate(input => input.getBoundingClientRect().top)
    letGo()
    await page.keyboard.type('athan')
    await expect(waiting(page)).toHaveCount(0)
    await page.keyboard.type(' B')
    await expect(text(page)).toBeFocused()
    await expect(text(page)).toHaveValue('Johnathan B Doe')
    expect(await text(page).evaluate(input => input.getBoundingClientRect().top)).toBe(top)
  })

  test('is saved with the blocks that wait, which come after as before', async ({ page }) => {
    const { letGo } = await open(page)
    const roots = page.locator('.entry-block')
    const uids = await roots.evaluateAll(all => all.map(el => el.dataset.uid))
    await text(page).fill('Jonathan')
    await page.keyboard.press('ControlOrMeta+s')
    await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')
    await expect(waiting(page)).not.toHaveCount(0)
    letGo()
    await expect(waiting(page)).toHaveCount(0)
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    await expect(text(page)).toHaveValue('Jonathan')
    expect(await roots.evaluateAll(all => all.map(el => el.dataset.uid))).toEqual(uids)
  })

  test('takes no room for footnotes that wait', async ({ page }) => {
    const make = async (schema, attributes) => {
      const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
      expect(response.ok(), await response.text()).toBeTruthy()
      return (await response.json()).id
    }
    const client_id = await make('E2eProject.Projects.Client', { name: 'Notes', slug: 'notes', status: 'published', language: 'en' })
    const entry_id = await make('E2eProject.Projects.Project', {
      title: 'Notes', slug: 'notes', introduction: '<p>A text.</p>', client_id, status: 'draft', language: 'en',
    })
    expect((await page.request.post('/e2e/setup_fixtures/many-field-footnotes')).ok()).toBeTruthy()
    const { held, letGo } = await holdQuestions(page)
    await page.goto(`/admin/projects/projects/update/${entry_id}`)
    await expect.poll(() => held.length).toBe(1)
    const notes = page.locator('.footnote-storage')
    await expect(notes.locator('[data-block-waits]')).toHaveCount(4)
    const height = () => notes.evaluate(el => el.scrollHeight)
    const before = await height()
    letGo()
    await expect(waiting(page)).toHaveCount(0)
    expect(before).toBe(await height())
  })

  test('can be sorted while the rest comes', async ({ page }) => {
    const { letGo } = await open(page)
    const roots = page.locator('.entry-block')
    const order = () => roots.evaluateAll(all => all.map(el => el.dataset.uid))
    const before = await order()
    const handle = roots.nth(3).locator('.sort-handle').first()
    await handle.scrollIntoViewIfNeeded()
    const { x, y, width } = await handle.boundingBox()
    const target = await roots.nth(1).boundingBox()
    await page.mouse.move(x + width / 2, y + 5)
    await page.mouse.down()
    await page.mouse.move(x + width / 2, y - 20, { steps: 5 })
    letGo()
    await expect(waiting(page)).toHaveCount(0)
    await page.mouse.move(x + width / 2, target.y + 30, { steps: 15 })
    await page.mouse.up()
    await syncLV(page)

    const after = await order()
    expect(after.indexOf(before[3])).toBeLessThan(3)
    expect(after.filter(uid => uid !== before[3])).toEqual(before.filter(uid => uid !== before[3]))
    await page.keyboard.press('ControlOrMeta+s')
    await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')
    await page.goto('/admin/pages/update/1')
    await expect(text(page)).toBeVisible()
    await expect(waiting(page)).toHaveCount(0)
    expect(await order()).toEqual(after)
  })

  test('is back from a lost connection as it was, with the caret in its last block', async ({ page }) => {
    await routeLiveSocket(page)
    await makeLong(page)
    await page.goto('/admin/pages/update/1')
    await expect(waiting(page)).toHaveCount(0)
    await syncLV(page)
    const name = page.locator('.block[data-block-type="module_entry"]').getByLabel('Name', { exact: true })
    await name.click()
    await name.evaluate(input => input.setSelectionRange(4, 4))
    const place = () => name.evaluate(input => [input.selectionStart, Math.round(input.getBoundingClientRect().top)])
    const before = await place()
    const block = await name.elementHandle()
    await dropConnection(page)
    await restoreConnection(page)
    await syncLV(page)
    await expect(waiting(page)).toHaveCount(0)
    expect(await block.evaluate(el => el.isConnected)).toBe(true)
    await expect(name).toBeFocused()
    expect(await place()).toEqual(before)
  })
})
