import { test, expect } from '../../test-support/setupAuth'
import { setEntryStatus, syncLV } from '../../utils'

const values = options => options.evaluateAll(rows => rows.map(row => row.querySelector('input[name$="[value]"]').value))

// Drags the last option to the top, by its handle
async function dragLastFirst(page, options) {
  await options.last().scrollIntoViewIfNeeded()
  const from = await options.last().locator('.sort-handle').boundingBox()
  const to = await options.first().locator('.sort-handle').boundingBox()
  await page.mouse.move(from.x + from.width / 2, from.y + from.height / 2)
  await page.mouse.down()
  await page.mouse.move(to.x + to.width / 2, to.y + 2, { steps: 20 })
  await page.mouse.up()
  await syncLV(page)
}

test('an option of a select variable is dragged to another place, and the save keeps it', async ({ page }) => {
  const option = value => ({ value, label: { en: value } })
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Pages.Page', creator_id: 1, fields: ['id'],
      attributes: {
        title: 'Page with options', uri: 'page-with-options', language: 'en', status: 'published', template: 'default.html',
        vars: [{
          type: 'select', key: 'layout', label: { en: 'Layout' }, value: 'grid', placement: 'content', width: 'full',
          options: ['grid', 'list', 'masonry'].map(option),
        }],
      },
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()

  const options = page.locator('.subform-entry .variable-option')
  const open = async () => {
    await page.goto(`/admin/pages/update/${id}`)
    await syncLV(page)
    await page.getByRole('button', { name: 'Advanced' }).click()
    await syncLV(page)
    await page.locator('.subform-entry .variable-header').click()
    await syncLV(page)
  }

  await open()
  await expect.poll(() => values(options)).toEqual(['grid', 'list', 'masonry'])
  await dragLastFirst(page, options)
  await expect.poll(() => values(options)).toEqual(['masonry', 'grid', 'list'])

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/pages')
  await open()
  await expect.poll(() => values(options)).toEqual(['masonry', 'grid', 'list'])
})
