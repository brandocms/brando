import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { seededMedia } from '../../test-support/seededMedia'
import { entrySaved, syncLV } from '../../utils'

// What an editor holds stays where they hold it, in the order they see, whatever the
// server draws meanwhile: the answer to their own save, or what a colleague does in the
// same list. The drop is done to the list there is by then.

test.setTimeout(90000)
// Every row is on screen: a drag that scrolls has other places to go
test.use({ viewport: { width: 1440, height: 2600 } })

const create = async (page, schema, attributes) => {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  return (await response.json()).id
}

const values = (rows, input) => rows.evaluateAll((rows, input) => rows.map(row => row.querySelector(input).value), input)
const ROWS = ['one', 'two', 'three', 'four']

const pageWith = async (page, group, module) => {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill('Held')
  await page.getByLabel('URI').fill('held')
  await page.getByRole('button', { name: 'Add block' }).click()
  await page.getByRole('button', { name: group }).click()
  await page.locator('.module-picker').getByRole('button', { name: module }).click()
  await syncLV(page)
}

const saved = async page => {
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
  return page.url()
}

// Each list has four rows, which go by `names`
const lists = {
  "an entry's rows": {
    create: async page => {
      const inline_rows = ROWS.map((title, sequence) => ({ sequence, title, status: 'published' }))
      const id = await create(page, 'E2eProject.Projects.Client', {
        name: 'Held', slug: 'held', status: 'draft', language: 'en', inline_rows,
      })
      return `/admin/projects/clients/update/${id}`
    },
    open: page => page.getByRole('button', { name: 'Inline fields' }).click(),
    field: 'Name',
    rows: page => page.locator('#client_inline_rows-sortable > .subform-entry'),
    names: rows => values(rows, 'input[name$="[title]"]'),
    handle: '.subform-handle',
  },
  "an entry's pictures": {
    create: async page => {
      const client_id = await create(page, 'E2eProject.Projects.Client', {
        name: 'Held', slug: 'held', status: 'published', language: 'en',
      })
      const id = await create(page, 'E2eProject.Projects.Project', {
        title: 'Held', slug: 'held', client_id, introduction: '<p>Intro</p>', status: 'published', language: 'en',
      })
      const schema = 'E2eProject.Projects.Project'
      const files = ['image.jpg', 'image2.jpg', 'image.jpg', 'image2.jpg']
      await seededMedia(page, 'gallery', `gallery:${schema}:project_gallery`, files, { schema, id })
      return `/admin/projects/projects/update/${id}`
    },
    rows: page => page.locator('.gallery-input .gallery-object'),
    names: rows => rows.evaluateAll(rows => rows.map(row => row.id)),
    handle: 'img',
    grid: true,
  },
  'blocks': {
    create: async page => {
      const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 4 } })
      expect(response.ok(), await response.text()).toBeTruthy()
      return `/admin/pages/update/${(await response.json()).id}`
    },
    rows: page => page.locator('.entry-block'),
    names: rows => values(rows, '.header-block textarea'),
    handle: '.sort-handle',
  },
  "a table's rows": {
    create: async page => {
      await pageWith(page, 'TABLES', 'Person List')
      const rows = page.locator('.table-rows .table-row')
      for (const [index, name] of ROWS.entries()) {
        await page.getByTestId('add-table-row').click()
        await expect(rows).toHaveCount(index + 1)
        await rows.nth(index).getByRole('textbox', { name: 'Name' }).fill(name)
        await syncLV(page)
      }
      return saved(page)
    },
    rows: page => page.locator('.table-rows .table-row'),
    names: rows => values(rows, 'input[name$="[value]"]'),
    handle: '.sort-handle',
  },
  "a selection's entries": {
    create: async page => {
      // The seeds have three
      const schema = 'E2eProject.Projects.Project'
      const client_id = await create(page, 'E2eProject.Projects.Client', {
        name: 'Held', slug: 'held', status: 'published', language: 'en',
      })
      const project = { title: 'Held', slug: 'held', client_id, introduction: '<p>Intro</p>', status: 'published', language: 'en' }
      // It can be picked once it has been saved
      await page.goto(`/admin/projects/projects/update/${await create(page, schema, project)}`)
      await syncLV(page)
      const answered = entrySaved(page)
      await page.keyboard.press('ControlOrMeta+s')
      await answered
      await pageWith(page, 'DATASOURCE', 'Featured Projects')
      await page.getByRole('button', { name: 'Select entries' }).click()
      for (let index = 0; index < 4; index++) {
        await page.locator('[id^="select-entries-"] .identifier').nth(index).click()
        await expect(page.locator('.selected-entries .identifier')).toHaveCount(index + 1)
      }
      await page.locator('[id^="select-entries-"] .modal-close').click()
      await syncLV(page)
      return saved(page)
    },
    rows: page => page.locator('.selected-entries .identifier'),
    names: rows => rows.evaluateAll(rows => rows.map(row => row.dataset.id)),
    handle: 'xpath=.',
  },
}

// Picks up the row at `from` and holds it in the place of the one at `to`. In a grid it
// rests on the middle of that: Sortable takes no row that glides to its place, and looks
// again under a pointer that is still.
const hold = async (page, { rows, handle, grid }, from, to) => {
  const grip = rows(page).nth(from).locator(handle).first()
  await grip.hover()
  // What is around a block's handle can be under the pointer for a moment
  await expect.poll(() => grip.evaluate(el => el.matches(':hover'))).toBe(true)
  const [start, end] = [await grip.boundingBox(), await rows(page).nth(to).boundingBox()]
  const across = grid ? end.x + end.width / 2 : start.x + start.width / 2
  const down = end.y + (grid ? end.height / 2 : to < from ? 4 : end.height - 4)
  await page.mouse.down()
  await page.mouse.move(start.x + start.width / 2, start.y + start.height / 2 + (to < from ? -12 : 12), { steps: 4 })
  await page.mouse.move(across, down, { steps: 20 })
  await expect(rows(page).nth(to)).toHaveClass(/is-sorting/)
}

// Counts how often what is at `row` is taken out of the page, by which an embed in it
// loads again. A move in the page isn't that. It is in a shadow root, which LiveView
// leaves alone.
const watchLeaving = (rows, at) => rows.nth(at).evaluate(row => {
  window.left = 0
  if (!customElements.get('leaves-page')) {
    customElements.define('leaves-page', class extends HTMLElement {
      connectedMoveCallback() {}
      disconnectedCallback() { window.left++ }
    })
  }
  const shadow = row.querySelector('div, section, span').attachShadow({ mode: 'open' })
  shadow.append(document.createElement('slot'), document.createElement('leaves-page'))
})

for (const [name, list] of Object.entries(lists)) {
  const shown = page => list.names(list.rows(page).and(page.locator(':not(.sortable-fallback)')))

  const start = async (page, other) => {
    const url = await list.create(page)
    const server = await replies(page)
    for (const view of [page, other]) {
      await view.goto(url)
      await syncLV(view)
      await list.open?.(view)
      await expect(list.rows(view)).toHaveCount(4)
      await syncLV(view)
    }
    return { server, order: await shown(page) }
  }

  const agree = async (views, order) => {
    for (const view of views) await expect.poll(() => shown(view)).toEqual(order)
  }

  const drag = async (page, from, to) => {
    await hold(page, list, from, to)
    await page.mouse.up()
  }

  test(`${name}: one that is held stays so when the answer to a save comes`, async ({ page, secondUserPage }) => {
    const { server, order: [one, two, three, four] } = await start(page, secondUserPage)
    await drag(page, 3, 0)
    await agree([page, secondUserPage], [four, one, two, three])
    await syncLV(page)
    const answered = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    server.hold()
    await hold(page, list, 2, 1)
    server.release()
    await answered
    await syncLV(page)

    expect(await shown(page)).toEqual([four, two, one, three])
    await page.mouse.up()
    await agree([page, secondUserPage], [four, two, one, three])
  })

  test(`${name}: one that is dragged back before the first answer is where it was`, async ({ page, secondUserPage }) => {
    const { server, order } = await start(page, secondUserPage)
    server.hold()
    await drag(page, 2, 0)
    // It glides there, as the others do to make room, and isn't taken hold of until it has
    await expect.poll(() => list.rows(page).evaluateAll(rows => rows.every(row => !row.animated))).toBe(true)
    await drag(page, 0, 2)
    expect(await shown(page)).toEqual(order)
    server.release()
    await syncLV(page)
    await agree([page, secondUserPage], order)
  })

  test(`${name}: one that is held stays so when a colleague moves another`, async ({ page, secondUserPage }) => {
    const { order: [one, two, three, four] } = await start(page, secondUserPage)
    const other = secondUserPage
    await hold(page, list, 2, 1)
    await watchLeaving(list.rows(page).and(page.locator(':not(.sortable-fallback)')), 1)
    await hold(other, list, 3, 0)
    await other.mouse.up()
    await agree([other], [four, one, two, three])
    // What they do next comes after that
    if (list.open) await other.getByRole('button', { name: 'Content', exact: true }).click()
    await other.getByLabel(list.field || 'Title', { exact: true }).fill('Theirs')
    await expect(page.getByLabel(list.field || 'Title', { exact: true })).toHaveValue('Theirs')

    expect(await shown(page)).toEqual([one, three, two, four])
    await page.mouse.up()
    expect(await page.evaluate(() => window.left)).toBe(0)
    await agree([page, other], [four, one, three, two])
  })
}

test.describe('a row of a table that is held', () => {
  const list = lists["a table's rows"]
  const names = page => list.names(list.rows(page).and(page.locator(':not(.sortable-fallback)')))
  const open = async (page, other) => {
    const url = await list.create(page)
    for (const view of [page, other]) {
      await view.goto(url)
      await expect(list.rows(view)).toHaveCount(4)
      await syncLV(view)
    }
  }
  // What comes before it has come, too
  const heard = async (page, other) => {
    await other.getByLabel('Title', { exact: true }).fill('Theirs')
    await expect(page.getByLabel('Title', { exact: true })).toHaveValue('Theirs')
  }

  test('is dropped below one that a colleague has added meanwhile', async ({ page, secondUserPage: other }) => {
    await open(page, other)
    await hold(page, list, 3, 2)
    await other.getByTestId('add-table-row').click()
    await expect(list.rows(other)).toHaveCount(5)
    await heard(page, other)
    const end = await list.rows(page).and(page.locator(':not(.sortable-fallback)')).last().boundingBox()
    await page.mouse.move(end.x + 20, end.y + end.height - 4, { steps: 20 })
    await expect.poll(() => names(page)).toEqual(['one', 'two', 'three', '', 'four'])
    await page.mouse.up()
    for (const view of [page, other]) await expect.poll(() => names(view)).toEqual(['one', 'two', 'three', '', 'four'])
  })

  test('is held no more when a colleague takes it out', async ({ page, secondUserPage: other }) => {
    await open(page, other)
    const errors = []
    page.on('pageerror', error => errors.push(error.message))
    await hold(page, list, 2, 1)
    await list.rows(other).nth(2).locator('.subform-delete').click()
    await expect(list.rows(other)).toHaveCount(3)
    await heard(page, other)
    await expect(page.locator('.sortable-fallback')).toHaveCount(0)
    await page.mouse.up()
    for (const view of [page, other]) await expect.poll(() => names(view)).toEqual(['one', 'two', 'four'])
    expect(errors).toEqual([])
    // And the next drag is as any other
    await hold(page, list, 2, 0)
    await page.mouse.up()
    for (const view of [page, other]) await expect.poll(() => names(view)).toEqual(['four', 'one', 'two'])
  })
})
