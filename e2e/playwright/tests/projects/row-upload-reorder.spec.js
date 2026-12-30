import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { drag } from '../../test-support/richTextRows'
import { replies } from '../../test-support/latency'
import { seededMedia } from '../../test-support/seededMedia'

// An upload into a row names the row by its key as well as its index, so it
// lands in the row it was started in when the rows are reordered while it
// uploads (#3899): the key is the one the browser takes when the file is
// picked. The upload's frames are held on the socket until the rows have
// changed. A removed row and a new row saved meanwhile are in
// subform_relation_test.exs and table_row_upload_test.exs.

async function holdUploads(page) {
  const held = []
  let hold = true
  await page.routeWebSocket(/\/live\/websocket/, ws => {
    const server = ws.connectToServer()
    ws.onMessage(message => {
      const upload = typeof message === 'string' ? message.includes('"lvu:') : message.includes('lvu:')
      if (hold && upload) held.push(message)
      else server.send(message)
    })
    held.server = server
  })
  return {
    held,
    hold() {
      hold = true
    },
    release() {
      hold = false
      for (const message of held.splice(0)) held.server.send(message)
    },
  }
}

async function fixture(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

// The field's own media field; a variable's image modal holds another
const imageField = row => row.locator('.media-field[data-asset-type=image]:not([id$="-var-uploader"])')

test.describe('subform rows', () => {
  const rows = page => page.locator('.subform--table .subform-table-body > .subform-entry')
  const titleOf = row => row.locator('input[name$="[title]"]')

  // By their places: a typed title has no `value` attribute until its input is
  // drawn again
  async function reordered(page) {
    await drag(page, rows, 0, 1)
    const [second, first] = [rows(page).nth(0), rows(page).nth(1)]
    await expect(titleOf(second)).toHaveValue('Second')
    await expect(titleOf(first)).toHaveValue('First')
    return { first: imageField(first), second: imageField(second) }
  }

  async function twoRows(page) {
    await page.goto('/admin/projects/clients/create')
    await syncLV(page)
    await page.getByRole('textbox', { name: 'Name' }).fill('Row uploads')
    await page.getByRole('button', { name: 'Inline fields' }).click()
    await syncLV(page)
    for (const title of ['First', 'Second']) {
      const count = await rows(page).count()
      await page.locator('.subform--table').getByRole('button', { name: 'Add entry' }).click()
      await expect(rows(page)).toHaveCount(count + 1)
      await titleOf(rows(page).nth(count)).fill(title)
      await syncLV(page)
    }
  }

  test('an upload lands in its row after the rows are reordered', async ({ page }) => {
    const uploads = await holdUploads(page)
    await twoRows(page)

    await imageField(rows(page).nth(0)).locator('input[type=file]').setInputFiles('./fixtures/image.jpg')
    await expect.poll(() => uploads.held.length).toBeGreaterThan(0)

    const { first, second } = await reordered(page)
    uploads.release()
    await expect(first).toHaveAttribute('data-asset-id', /^\d+$/, { timeout: 20000 })
    await syncLV(page)
    await expect(second).not.toHaveAttribute('data-asset-id', /./)
  })

  // The drawer's own upload, finishing after the drawer is closed
  test("an upload from a row's drawer lands in its row after the rows are reordered", async ({ page }) => {
    const uploads = await holdUploads(page)
    uploads.release()
    await twoRows(page)

    const field = imageField(rows(page).nth(0))
    await field.locator('input[type=file]').setInputFiles('./fixtures/image.jpg')
    await expect(field).toHaveAttribute('data-asset-id', /^\d+$/, { timeout: 20000 })
    const original = await field.getAttribute('data-asset-id')
    await syncLV(page)

    uploads.hold()
    // A row's field is one line: its actions are in the Change menu
    await field.getByRole('button', { name: 'Change', exact: true }).click()
    await page.getByRole('button', { name: 'Configure', exact: true }).locator('visible=true').click()
    const details = page.getByRole('dialog', { name: 'Image details', exact: true })
    await expect(details).toBeVisible()
    await page.locator('#image-drawer-upload-input').setInputFiles('./fixtures/image.jpg')
    await expect.poll(() => uploads.held.length).toBeGreaterThan(0)
    // The upload manager's list covers the drawer's buttons
    await page.keyboard.press('Escape')
    await expect(details).toBeHidden()

    const { first, second } = await reordered(page)
    uploads.release()
    await expect(first).not.toHaveAttribute('data-asset-id', original, { timeout: 20000 })
    await expect(first).toHaveAttribute('data-asset-id', /^\d+$/)
    await syncLV(page)
    await expect(second).not.toHaveAttribute('data-asset-id', /./)
  })

})

test.describe('block table rows', () => {
  const rows = page => page.locator('.table-rows .table-row')
  const nameOf = row => row.getByRole('textbox', { name: 'Name' })
  const row = (page, name) => rows(page).filter({ has: page.locator(`input[value="${name}"]`) })

  async function twoRows(page) {
    expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
    const table = await fixture(page, 'Brando.Content.TableTemplate', {
      name: 'Row portraits',
      vars: [
        { type: 'string', key: 'name', label: 'Name', placement: 'content', width: 'half', sequence: 0 },
        { type: 'image', key: 'portrait', label: 'Portrait', placement: 'content', width: 'half', sequence: 1 },
      ],
    })
    await fixture(page, 'Brando.Content.Module', {
      name: { en: 'Row portraits', no: 'Row portraits' }, namespace: { en: '04 TABLES', no: '04 TABELLER' },
      help_text: { en: 'A table with an image in each row' }, class: 'row-portraits', type: 'liquid',
      code: '<section>{% for row in block.table_rows %}<p>{{ row.name }}</p>{% endfor %}</section>',
      table_template_id: table.id, refs: [], vars: [], multi: false, datasource: false,
    })

    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.locator('#page_title').fill('Row portraits')
    await page.locator('#page_uri').fill('row-portraits')
    await page.getByRole('button', { name: 'Legg til blokk', exact: true }).click()
    await page.getByRole('button', { name: /TABELLER/ }).click()
    await page.getByRole('button', { name: 'Row portraits', exact: true }).click()
    await syncLV(page)
    for (const name of ['Alice', 'Bob']) {
      const count = await rows(page).count()
      await page.getByTestId('add-table-row').click()
      await expect(rows(page)).toHaveCount(count + 1)
      await nameOf(rows(page).nth(count)).fill(name)
      // Leaving the field sends its debounced change now. Pending, it went
      // out when the drag handle took focus, and its reply landed mid-drag
      // and cancelled the drag.
      await nameOf(rows(page).nth(count)).blur()
      await syncLV(page)
    }
  }

  async function saveBeforePortraitReply(page, newName) {
    const socket = await replies(page)
    const { id } = await seededMedia(page, 'image', 'default', ['image.jpg'])
    await twoRows(page)
    const first = rows(page).first()
    await imageField(first).getByRole('button', { name: 'Legg til', exact: true }).click()
    await imageField(first).getByRole('button', { name: 'Velg bilde', exact: true }).click()
    const pick = page.locator(`#image-picker .image-picker__image[phx-value-id="${id}"]`)
    await expect(pick).toBeVisible()
    await syncLV(page)
    socket.hold()
    const selected = socket.sent(frame => frame.includes('"select_image"'))
    await pick.click()
    await selected
    if (newName) await nameOf(first).fill(newName)
    await page.keyboard.press('ControlOrMeta+s')
    socket.release()
    await expect(page).toHaveURL(/\/admin\/pages\/update\/\d+/)
    await page.reload()
    await syncLV(page)
    await expect(rows(page)).toHaveCount(2)
    await expect(nameOf(first)).toHaveValue(newName ?? 'Alice')
    await expect(imageField(first)).toHaveAttribute('data-asset-id', String(id))
    await expect(nameOf(rows(page).last())).toHaveValue('Bob')
    await expect(imageField(rows(page).last())).not.toHaveAttribute('data-asset-id', /./)
  }

  test('the first save keeps a picked portrait before its reply without another edit', async ({ page }) => {
    await saveBeforePortraitReply(page)
  })

  test('the first save keeps a picked portrait and the name typed before its reply', async ({ page }) => {
    await saveBeforePortraitReply(page, 'Alicia')
  })

  async function dragRow(page, from, to) {
    const source = await rows(page).nth(from).locator('.sort-handle').boundingBox()
    const target = await rows(page).nth(to).locator('.sort-handle').boundingBox()
    await page.mouse.move(source.x + source.width / 2, source.y + source.height / 2)
    await page.mouse.down()
    await page.mouse.move(source.x + source.width / 2 + 12, source.y + source.height / 2, { steps: 4 })
    await page.mouse.move(target.x + target.width / 2, target.y + (to < from ? 2 : target.height - 2), { steps: 25 })
    await page.mouse.up()
    await syncLV(page)
  }

  test('an upload lands in its row after the rows are reordered', async ({ page }) => {
    const uploads = await holdUploads(page)
    await twoRows(page)

    await imageField(rows(page).nth(0)).locator('input[type=file]').setInputFiles('./fixtures/image.jpg')
    await expect.poll(() => uploads.held.length).toBeGreaterThan(0)

    await dragRow(page, 0, 1)
    await expect(nameOf(rows(page).nth(0))).toHaveValue('Bob')

    uploads.release()
    await expect(imageField(row(page, 'Alice'))).toHaveAttribute('data-asset-id', /^\d+$/, { timeout: 20000 })
    await syncLV(page)
    await expect(imageField(row(page, 'Bob'))).not.toHaveAttribute('data-asset-id', /./)
  })

})
