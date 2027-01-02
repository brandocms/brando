import { test, expect } from '../../test-support/setupAuth'
import { recordFormPatches } from '../../test-support/formPatches'
import { dropConnection, restoreConnection, routeLiveSocket, syncLV, workStored } from '../../utils'

// An edit in a list is about one row (#4381). The other rows are neither sent
// with it nor gone through for it, by its editor's browser or a colleague's.
// The bytes sent back are in test/brando_admin/live/row_edit_cost_test.exs.

const COUNT = 12
const rows = page => page.locator('#client_inline_rows-sortable > .subform-entry')
const titleOf = row => row.locator('input[name$="[title]"]')
const titles = page => rows(page).evaluateAll(rows => rows.map(row => row.querySelector('input[name$="[title]"]').value))
const rowsIn = names => [...new Set(names.map(name => name.match(/\[inline_rows\]\[(\d+)\]\[/)?.[1]).filter(Boolean))]

async function openRows(page, id) {
  await page.goto(`/admin/projects/clients/update/${id}`)
  await syncLV(page)
  await page.getByRole('button', { name: 'Inline fields' }).click()
  await expect(rows(page)).toHaveCount(COUNT)
  await syncLV(page)
}

// What is put in the rows or taken out of them from now on
const watchNodes = page => rows(page).first().evaluate(row => {
  window.nodesPutIn = []
  new MutationObserver(changes => window.nodesPutIn.push(...changes.map(({ target }) => target.name || target.className)))
    .observe(row.parentElement, { childList: true, subtree: true })
})

const moveLastFirst = page => rows(page).last().evaluate(row => {
  row.parentElement.prepend(row)
  row.querySelector('[data-sort-input]').dispatchEvent(new Event('input', { bubbles: true }))
})

let id
let sent

test.beforeEach(async ({ page, secondUserPage }) => {
  const inline_rows = Array.from({ length: COUNT }, (_, sequence) => ({ sequence, title: `Row ${sequence}`, notes: 'A note', status: 'published' }))
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client',
      attributes: { name: 'Rows', slug: 'rows', status: 'draft', language: 'en', inline_rows },
      creator_id: 1,
      fields: ['id']
    }
  })
  expect(response.ok(), await response.text()).toBe(true)
  id = (await response.json()).id

  sent = []
  page.on('websocket', ws => ws.on('framesent', ({ payload }) => {
    if (typeof payload !== 'string') return
    const { event, value } = JSON.parse(payload)[4] || {}
    if (event === 'validate') sent.push([...new URLSearchParams(value).keys()])
  }))

  await routeLiveSocket(page)
  for (const user of [page, secondUserPage]) await openRows(user, id)
})

test('a key sends and patches its own row, for its editor and for a colleague', async ({ page, secondUserPage }) => {
  const [input, theirs] = [page, secondUserPage].map(user => titleOf(rows(user).nth(5)))
  // The first change marks the entry as changed
  await input.fill('Typed')
  await expect(theirs).toHaveValue('Typed')
  for (const user of [page, secondUserPage]) await syncLV(user)
  sent.length = 0

  const recorded = [await recordFormPatches(page, input), await recordFormPatches(secondUserPage, theirs)]
  for (const user of [page, secondUserPage]) await watchNodes(user)
  await input.pressSequentially('!')
  await expect(input).toHaveValue(/!/)
  await expect(theirs).toHaveValue(await input.inputValue())

  const own = rowsIn([await input.getAttribute('name')])
  for (const finish of recorded) expect(rowsIn((await finish()).fields)).toEqual(own)
  // One that comes or goes, a text in a textarea too, has the browser work out the style of the whole list
  for (const user of [page, secondUserPage]) expect(await user.evaluate(() => window.nodesPutIn)).toEqual([])
  expect(sent.map(rowsIn)).toEqual([own])
})

// Each of the other rows is the one it was, under the name it had. With its
// place in the names, all the rows after the changed one were other rows.
test('a row that is moved, inserted or removed leaves the others as they are', async ({ page, secondUserPage }) => {
  const users = [page, secondUserPage]

  const mark = user => rows(user).evaluateAll(rows => rows.forEach(row => {
    row.known = [...row.querySelectorAll('input[name], select[name], textarea[name]')].map(el => [el, el.name])
  }))

  const changed = user => rows(user).evaluateAll(rows => rows.flatMap((row, place) =>
    row.known?.every(([el, name]) => row.contains(el) && el.name === name) ? [] : [place]))

  const each = async (order, places) => {
    for (const user of users) {
      await expect.poll(() => titles(user)).toEqual(order)
      await syncLV(user)
      expect(await changed(user)).toEqual(places)
      await mark(user)
    }
  }

  for (const user of users) await mark(user)
  const order = await titles(page)

  await moveLastFirst(page)
  order.unshift(order.pop())
  await each(order, [])

  await rows(page).nth(2).locator('.subform-insert').evaluate(button => button.click())
  order.splice(2, 0, 'New row')
  await each(order, [2])

  await rows(page).nth(1).locator('.subform-delete').click()
  order.splice(1, 1)
  await each(order, [])
})

// A deploy takes the server from every open page. LiveView gives back what a
// form held only to one with the same `phx-change`, and Brando 0.54 drew
// "validate". A page of its own version sends every row, like a save.
test('a page opened before an upgrade keeps what is typed during it', async ({ page, secondUserPage }) => {
  await page.locator('form.main-form').evaluate(form => form.setAttribute('phx-change', 'validate'))
  await dropConnection(page)
  await titleOf(rows(page).nth(3)).fill('Typed during the deploy')
  await restoreConnection(page)

  await expect(titleOf(rows(page).nth(3))).toHaveValue('Typed during the deploy')
  await expect(titleOf(rows(secondUserPage).nth(3))).toHaveValue('Typed during the deploy')
})

// The rows are in the new order when the connection is back. The page says
// which one it had drawn, so the drag is told from the colleague's.
const dragRow = async (page, place, onto) => {
  const [from, to] = [rows(page).nth(place), rows(page).nth(onto)].map(row => row.locator('.subform-handle'))
  await from.scrollIntoViewIfNeeded()
  const [start, end] = [await from.boundingBox(), await to.boundingBox()]
  await page.mouse.move(start.x + start.width / 2, start.y + start.height / 2)
  await page.mouse.down()
  await page.mouse.move(end.x + end.width / 2, end.y + end.height / 2, { steps: 10 })
  await page.mouse.up()
}

test('a row dragged offline leaves the one a colleague moved meanwhile', async ({ page, secondUserPage }) => {
  // The rows' numbers, which name their inputs, don't say where they are
  await moveLastFirst(page)
  const order = await titles(page)
  await expect.poll(() => titles(secondUserPage)).toEqual(order)
  for (const user of [page, secondUserPage]) await syncLV(user)
  await dropConnection(page)

  await dragRow(page, 4, 2)
  const dragged = order.toSpliced(4, 1).toSpliced(2, 0, order[4])
  await expect.poll(() => titles(page)).toEqual(dragged)

  await moveLastFirst(secondUserPage)
  await syncLV(secondUserPage)
  await restoreConnection(page)
  const both = [dragged.at(-1), ...dragged.slice(0, -1)]
  for (const user of [page, secondUserPage]) await expect.poll(() => titles(user)).toEqual(both)
})

test('typing offline in a dragged row and in one a colleague moved meanwhile is in both, once', async ({ page, secondUserPage }) => {
  await moveLastFirst(page)
  const order = await titles(page)
  await expect.poll(() => titles(secondUserPage)).toEqual(order)
  for (const user of [page, secondUserPage]) await syncLV(user)
  await dropConnection(page)

  const type = (place, text) => rows(page).nth(place).locator('input[name$="[title]"]').fill(text)
  await type(4, 'Before the drag')
  await dragRow(page, 4, 2)
  await type(2, 'Dragged')
  await type((await titles(page)).length - 1, 'Moved by a colleague')
  const typed = await titles(page)

  await moveLastFirst(secondUserPage)
  await syncLV(secondUserPage)
  await restoreConnection(page)
  await workStored(page)
  const both = [typed.at(-1), ...typed.slice(0, -1)]
  for (const user of [page, secondUserPage]) await expect.poll(() => titles(user)).toEqual(both)
})
