import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { replies } from '../../test-support/latency'

// Two editors in one price category, whose prices are stored in the category
// itself. What each does to a price stands beside what the other does, and an
// editor who is typing stays where they are when the list changes around them.

const rows = page => page.locator('.subform-entry')
const inputs = (page, name) => page.locator(`input[name^="price_category[prices]"][name$="[${name}]"]`)
const titles = page => inputs(page, 'title')
const texts = (page, name = 'title') => inputs(page, name).evaluateAll(all => all.map(input => input.value))

async function sharedTyping(page, mode) {
  const response = await page.request.post(`/e2e/collaborative-text/${mode}`)
  expect(response.ok(), await response.text()).toBe(true)
}

async function createCategory(page, names) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Prices.PriceCategory', creator_id: 1, fields: ['id'],
      attributes: { title: 'Two editors', status: 'published', prices: names.map(title => ({ title, price: 'kr 100,-' })) },
    },
  })
  expect(response.ok(), await response.text()).toBe(true)
  return `/admin/prices/price_categories/update/${(await response.json()).id}`
}

async function open(page, path, count) {
  await page.setViewportSize({ width: 1440, height: 1800 })
  await page.goto(path)
  await syncLV(page)
  await expect(rows(page)).toHaveCount(count)
}

// A listing's row shows its inputs once it is opened
async function edit(page, index) {
  const row = rows(page).nth(index)
  if (await row.locator('.subform-fields').isHidden()) await row.locator('.subform-summary-edit').click()
  await expect(titles(page).nth(index)).toBeVisible()
  return titles(page).nth(index)
}

async function bound(input, mode) {
  if (mode === 'on') await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
}

test.afterEach(async ({ page }) => sharedTyping(page, 'off'))

for (const mode of ['off', 'on']) {
  test(`both prices added before either editor saw the other's are kept, shared typing ${mode}`, async ({ page, secondUserPage }) => {
    await sharedTyping(page, mode)
    const links = [await replies(page), await replies(secondUserPage)]
    const editors = [page, secondUserPage]
    const path = await createCategory(page, ['First'])
    for (const editor of editors) await open(editor, path, 1)

    links.forEach(link => link.hold())
    for (const [i, editor] of editors.entries()) {
      const sent = links[i].sent(message => message.includes('"add_subentry"'))
      await editor.locator('.add-entry-button').click()
      await sent
    }
    links.forEach(link => link.release())
    for (const editor of editors) await expect(rows(editor)).toHaveCount(3)

    // Each fills in one of them, at the same time
    await Promise.all(editors.map(async (editor, i) => {
      const title = await edit(editor, i + 1)
      await title.focus()
      await bound(title, mode)
      await title.fill(['Amber', 'Blue'][i])
      await rows(editor).nth(i + 1).locator('input[name$="[price]"]').fill('kr 200,-')
    }))
    for (const editor of editors) {
      await expect.poll(() => texts(editor)).toEqual(['First', 'Amber', 'Blue'])
      await expect.poll(() => texts(editor, 'price')).toEqual(['kr 100,-', 'kr 200,-', 'kr 200,-'])
    }

    await secondUserPage.getByTestId('submit').click()
    await expect(secondUserPage).toHaveURL(/\/admin\/prices\/price_categories$/)
    await page.goto('/admin')
    await open(page, path, 3)
    expect(await texts(page)).toEqual(['First', 'Amber', 'Blue'])
  })

  test(`typing goes on in the same place while prices above it come and go, shared typing ${mode}`, async ({ page, secondUserPage }) => {
    await sharedTyping(page, mode)
    const path = await createCategory(page, ['First', 'Second', 'Third'])
    for (const editor of [page, secondUserPage]) await open(editor, path, 3)

    const input = await edit(page, 2)
    await input.focus()
    await bound(input, mode)
    await input.evaluate(el => el.setSelectionRange(3, 3))
    await page.keyboard.type('1', { delay: 20 })
    const element = await input.elementHandle()
    await expect.poll(async () => (await texts(secondUserPage))[2]).toBe('Thi1rd')

    // The colleague removes the first price, and moves the last to the top
    await rows(secondUserPage).nth(0).locator('.subform-delete').click()
    await expect(rows(page)).toHaveCount(2)
    await page.keyboard.type('2', { delay: 20 })
    const caret = () => element.evaluate(el => [document.activeElement === el, el.selectionStart, el.value])
    expect(await caret()).toEqual([true, 5, 'Thi12rd'])
    await expect.poll(() => texts(secondUserPage)).toEqual(['Second', 'Thi12rd'])

    const from = await rows(secondUserPage).nth(1).locator('.subform-handle').boundingBox()
    const to = await rows(secondUserPage).nth(0).locator('.subform-handle').boundingBox()
    await secondUserPage.mouse.move(from.x + from.width / 2, from.y + from.height / 2)
    await secondUserPage.mouse.down()
    await secondUserPage.mouse.move(to.x + to.width / 2, to.y - 4, { steps: 20 })
    await secondUserPage.mouse.up()
    await expect.poll(() => texts(page)).toEqual(['Thi12rd', 'Second'])
    await page.keyboard.type('3', { delay: 20 })
    expect(await caret()).toEqual([true, 6, 'Thi123rd'])
    for (const editor of [page, secondUserPage]) await expect.poll(() => texts(editor)).toEqual(['Thi123rd', 'Second'])

    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/prices\/price_categories$/)
    await secondUserPage.goto('/admin')
    await open(page, path, 2)
    expect(await texts(page)).toEqual(['Thi123rd', 'Second'])
  })
}

test('what an editor typed in a price a colleague removes is shown to them, and they can let it go', async ({ page, secondUserPage }) => {
  const path = await createCategory(page, ['First', 'Second'])
  for (const editor of [page, secondUserPage]) await open(editor, path, 2)
  const input = await edit(page, 1)
  await input.fill('Second, on')
  await expect.poll(async () => (await texts(secondUserPage))[1]).toBe('Second, on')
  await rows(secondUserPage).nth(1).locator('.subform-delete').click()

  await expect(rows(page)).toHaveCount(1)
  const notice = page.getByTestId('loose-rows')
  await expect(notice).toContainText('Second, on')
  await expect(secondUserPage.getByTestId('loose-rows')).toHaveCount(0)
  await notice.getByRole('button').click()
  await expect(notice).toHaveCount(0)

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/prices\/price_categories$/)
  await secondUserPage.goto('/admin')
  await open(page, path, 1)
})
