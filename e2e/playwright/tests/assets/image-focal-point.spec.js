import { test, expect } from '../../test-support/setupAuth'
import { seededMedia } from '../../test-support/seededMedia'
import { syncLV } from '../../utils'

// The focal point on an image's own form, set by clicking the image. Two
// editors have the form open.

const point = page => page.locator('.image-focal-field input[name^="image[focal]"]')
  .evaluateAll(inputs => inputs.map(input => input.value))

async function open(page, id) {
  await page.setViewportSize({ width: 1440, height: 1200 })
  await page.goto(`/admin/assets/images/update/${id}`)
  await syncLV(page)
  await expect(page.locator('.image-focal-figure img')).toBeVisible()
}

// Both coordinates are percentages of the image, rounded
async function click(page, x, y) {
  const area = page.locator('.image-focal-field .focus-point')
  const { width, height } = await area.boundingBox()
  await area.click({ position: { x: (width * x) / 100, y: (height * y) / 100 } })
  await expect.poll(() => point(page)).toEqual([String(x), String(y)])
  await syncLV(page)
}

async function save(page) {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/assets\/images(\?|$)/)
}

const credits = page => page.locator('input[name="image[credits][en]"]')

async function credit(page, text) {
  await credits(page).fill(text)
  await credits(page).blur()
  await syncLV(page)
}

test('a click on the image is kept through a save by the other editor', async ({ page, secondUserPage: other }) => {
  // Seeded without a focal point, which shows as the centre
  const { id } = await seededMedia(page, 'image', 'default', ['image.jpg'])
  for (const editor of [page, other]) await open(editor, id)
  expect(await point(page)).toEqual(['50', '50'])

  await click(other, 10, 20)
  await expect.poll(() => point(page)).toEqual(['10', '20'])
  const pin = editor => editor.locator('.image-focal-field .focus-point-pin').evaluate(el => [el.style.left, el.style.top])
  await expect.poll(() => pin(page)).toEqual(['10%', '20%'])
  await save(other)
  await credit(page, 'By the first editor')
  await save(page)

  for (const editor of [page, other]) {
    await open(editor, id)
    expect(await point(editor)).toEqual(['10', '20'])
    await expect(credits(editor)).toHaveValue('By the first editor')
  }

  // The other way round, over a stored point
  await click(page, 70, 60)
  await expect.poll(() => point(other)).toEqual(['70', '60'])
  await credit(other, 'By the second editor')
  await save(other)
  await open(other, id)
  expect(await point(other)).toEqual(['70', '60'])
  await expect(credits(other)).toHaveValue('By the second editor')
})
