import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The colours of a palette, picked in the colour picker, which writes a hidden
// input. What the picker shows is what the form has.

const rows = page => page.locator('.subform-entry')
const color = (page, index) => rows(page).nth(index).locator('input[type="hidden"][name$="[hex_value]"]')
const shown = (page, index) => rows(page).nth(index).locator('.color-hex')
const text = (page, index, name) => rows(page).nth(index).locator(`input[name$="[${name}]"]`)

async function open(page, id) {
  await page.setViewportSize({ width: 1440, height: 1200 })
  await page.goto(`/admin/config/content/palettes/update/${id}`)
  await syncLV(page)
}

async function fill(page, input, value) {
  await input.fill(value)
  await input.blur()
  await syncLV(page)
}

// As typed in the picker's own field
async function pick(page, index, hex) {
  await rows(page).nth(index).locator('.circle-and-hex').click()
  const picker = rows(page).nth(index).locator('.picker_wrapper')
  await expect(picker).toBeVisible()
  if (hex) await picker.locator('.picker_editor input').fill(hex)
  await picker.locator('.picker_done button').click()
  await expect(picker).toBeHidden()
  if (hex) await expect(color(page, index)).toHaveValue(hex)
  await syncLV(page)
}

test('a colour is the one picked, also in a new row and after it was cleared', async ({ page, secondUserPage: other }) => {
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Content.Palette', creator_id: 1, fields: ['id'],
      attributes: { name: 'Autumn', key: 'autumn', namespace: 'articles', status: 'published', colors: [{ name: 'Rust', key: 'rust', hex_value: '#B5532A' }] },
    },
  })
  expect(response.ok(), await response.text()).toBe(true)
  const { id } = await response.json()
  for (const editor of [page, other]) await open(editor, id)

  await page.locator('.add-entry-button').click()
  for (const editor of [page, other]) await expect(rows(editor)).toHaveCount(2)

  // Opened and closed again, the picker has picked nothing
  await pick(page, 1)
  await expect(shown(page, 1)).toHaveText('(no color)')
  await fill(page, text(page, 1, 'name'), 'Moss')
  await expect(color(page, 1)).toHaveValue('')

  await pick(page, 1, '#5d6b2f')
  await fill(page, text(page, 1, 'key'), 'moss')
  await expect(color(page, 1)).toHaveValue('#5d6b2f')
  await expect(color(other, 1)).toHaveValue('#5d6b2f')

  // The same one again, once it was cleared here or changed by the other editor
  await rows(page).nth(1).locator('.clear-color').click()
  await expect(color(other, 1)).toHaveValue('')
  await syncLV(page)
  await pick(page, 1, '#5d6b2f')
  await expect(color(other, 1)).toHaveValue('#5d6b2f')
  await pick(other, 1, '#112233')
  await expect(color(page, 1)).toHaveValue('#112233')
  await pick(page, 1, '#5d6b2f')
  await expect(color(other, 1)).toHaveValue('#5d6b2f')

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/config\/content\/palettes$/)
  await open(page, id)
  await expect(color(page, 1)).toHaveValue('#5d6b2f')
  // Nobody touched the first one, which is stored as it was written
  await expect(color(page, 0)).toHaveValue('#B5532A')
})
