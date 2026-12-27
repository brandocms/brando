import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { seededMedia } from '../../test-support/seededMedia'
import { syncLV } from '../../utils'

async function createVarPage(page, title) {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill(title)
  await page.getByLabel('URI').fill(title.toLowerCase().replaceAll(' ', '-'))
  await page.getByRole('button', { name: 'Add block' }).click()
  await page.getByRole('button', { name: '07 VAR UPLOAD TEST' }).click()
  await expect(page.locator('.module-picker-namespace.active')).toContainText('07 VAR UPLOAD TEST')
  await page.getByRole('button', { name: 'Image and File Vars' }).click()
  await syncLV(page)
}

// Half-width media variables are one line on a desktop. In a phone's half of
// a row the menu goes under the details and the label above the field, so
// the Add button never covers the details or leaves its cell.
test('half-width media variables keep their Add button clear of their details', async ({ page }) => {
  await createVarPage(page, 'Var Narrow Layout Test')
  const layout = () =>
    page.evaluate(() =>
      ['image', 'file'].map(type => {
        const field = document.querySelector(`.media-field[data-kind="block_var"][id$="-${type}-media"]`)
        if (!field) return { type, mounted: false }
        const cell = field.closest('.variable').getBoundingClientRect()
        const button = field.querySelector('.media-action-menu > .media-button').getBoundingClientRect()
        const copy = field.querySelector('.media-field-copy').getBoundingClientRect()
        const overlaps = button.left < copy.right && copy.left < button.right && button.top < copy.bottom && copy.top < button.bottom
        return { type, overlaps, inside: button.right <= cell.right + 0.5, below: button.top >= copy.bottom - 0.5 }
      })
    )

  // The block can mount after its picker closes. Check both fields in the
  // same layout pass, including while the narrow screen rearranges the menu.
  const expectLayout = below =>
    expect.poll(layout).toEqual([
      { type: 'image', overlaps: false, inside: true, below },
      { type: 'file', overlaps: false, inside: true, below }
    ])

  await expectLayout(false)
  await page.setViewportSize({ width: 390, height: 844 })
  await expectLayout(true)
})

async function pickImageBeforeReply(page) {
  const socket = await replies(page)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const { id } = await seededMedia(page, 'image', 'default', ['image.jpg'])
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.locator('#page_title').fill('Picked image')
  await page.locator('#page_uri').fill('picked-image')
  await page.getByRole('button', { name: 'Legg til blokk', exact: true }).click()
  await page.getByRole('button', { name: '07 VAR UPLOAD TEST' }).click()
  await page.getByRole('button', { name: 'Bilde- og filvariabler' }).click()
  const image = page.locator('.block-vars .media-field--line[data-var-key="my_image"]')
  await image.getByRole('button', { name: 'Legg til', exact: true }).click()
  await image.getByRole('button', { name: 'Velg bilde', exact: true }).click()
  const pick = page.locator(`#image-picker .image-picker__image[phx-value-id="${id}"]`)
  await expect(pick).toBeVisible()
  await syncLV(page)

  socket.hold()
  const selected = socket.sent(frame => frame.includes('"select_image"'))
  await pick.click()
  await selected
  return { socket, image, id }
}

test('the first save includes an image picked before its reply reaches the new page', async ({ page }) => {
  const { socket, image, id } = await pickImageBeforeReply(page)
  await page.keyboard.press('ControlOrMeta+s')
  socket.release()
  await expect(page).toHaveURL(/\/admin\/pages\/update\/\d+/)
  await page.reload()
  await syncLV(page)
  await expect(image).toHaveAttribute('data-asset-id', String(id))
})

test('typing Notes before a picked image arrives saves both on the first write', async ({ page }) => {
  const { socket, image, id } = await pickImageBeforeReply(page)
  const notes = page.locator('.block-vars input[name$="[value]"]').filter({ visible: true })
  await notes.fill('New notes')
  await page.keyboard.press('ControlOrMeta+s')
  socket.release()
  await expect(page).toHaveURL(/\/admin\/pages\/update\/\d+/)
  await page.reload()
  await syncLV(page)
  await expect(notes).toHaveValue('New notes')
  await expect(image).toHaveAttribute('data-asset-id', String(id))
})

test('saving between a replacement and its removal keeps the image removed', async ({ page }) => {
  const { socket, image, id } = await pickImageBeforeReply(page)
  socket.release()
  await expect(image).toHaveAttribute('data-asset-id', String(id))
  await syncLV(page)
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/admin\/pages\/update\/\d+/)
  await page.reload()
  await syncLV(page)
  await expect(image).toHaveAttribute('data-asset-id', String(id))

  const { id: replacement } = await seededMedia(page, 'image', 'default', ['image2.jpg'])
  const menu = image.locator('.media-action-menu > .media-button')
  await menu.click()
  await image.getByRole('button', { name: 'Velg bilde', exact: true }).click()
  const pick = page.locator(`#image-picker .image-picker__image[phx-value-id="${replacement}"]`)
  await expect(pick).toBeVisible()
  await syncLV(page)

  socket.hold()
  const selected = socket.replyTo('select_image')
  const removed = socket.received(socket.replyTo('reset_image'))
  await pick.click()
  await menu.click()
  await image.getByRole('button', { name: 'Fjern', exact: true }).click()
  await removed

  // The first patch publishes the replacement while Remove is still in flight.
  const published = socket.sent(message => message.includes('"validate_block"'))
  socket.releaseThrough(selected)
  await published
  await expect(image).toHaveAttribute('data-asset-id', String(replacement))
  const saved = socket.received(message => message.includes('b:draft-reset'))
  await page.keyboard.press('ControlOrMeta+s')
  socket.release()
  await saved
  await page.reload()
  await syncLV(page)
  await expect(image.getByRole('button', { name: 'Legg til', exact: true })).toBeVisible()
  await expect(image).not.toHaveAttribute('data-asset-id', /./)
})
