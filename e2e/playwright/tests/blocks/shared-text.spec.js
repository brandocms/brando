import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

const flag = async (page, action) => {
  const response = await page.request.post('/e2e/collaborative-text/' + action)
  expect(response.ok(), await response.text()).toBeTruthy()
}

const create = async page => {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill('Coastal gardens')
  await page.getByLabel('URI').fill('coastal-gardens')
  await page.getByRole('button', { name: 'Add block' }).last().click()
  await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
  await page.getByRole('button', { name: 'HEEx Parity', exact: true }).click()
  await syncLV(page)
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: /Save and continue editing/ }).click()
  await expect(page).toHaveURL(/\/update\//)
  await expect(page.locator('.entry-block')).toHaveCount(1)
  return new URL(page.url()).pathname
}

const open = async (page, url) => {
  await page.goto(url)
  await syncLV(page)
  await expect(page.locator('.brando-form[data-text-session]')).toBeVisible()
  await expect(page.locator('.entry-block')).toHaveCount(1)
}

const ready = async input => {
  await input.focus()
  await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
}

const title = page => page.getByLabel('Title', { exact: true })
const headline = page => page.locator('.entry-block').getByLabel('Headline', { exact: true })
const header = page => page.locator('.entry-block .header-block textarea')
const save = async page => {
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: /Save and continue editing/ }).click()
  await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean', { timeout: 15000 })
}

test('disabled forms keep ordinary inputs without a text binding', async ({ page }) => {
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await title(page).focus()
  await expect(page.locator('[data-text-session]')).toHaveCount(0)
  expect(await title(page).evaluate(el => !!el.brandoText)).toBe(false)
})

test.describe('Shared text', () => {
  test.setTimeout(90000)
  test.beforeEach(async ({ page }) => flag(page, 'on'))
  test.afterEach(async ({ page }) => flag(page, 'off'))

  test('simultaneous entry edits, undo, block inputs and an immediate save by the peer', async ({ page, secondUserPage: other }) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    await Promise.all([ready(title(page)), ready(title(other))])
    await title(page).press('Home')
    await title(other).press('End')
    await Promise.all([page.keyboard.insertText('Our '), other.keyboard.insertText(' 🌱')])
    for (const user of [page, other]) await expect(title(user)).toHaveValue('Our Coastal gardens 🌱')
    await title(page).press('ControlOrMeta+z')
    await expect(title(other)).toHaveValue('Coastal gardens 🌱')
    await Promise.all([ready(header(page)), ready(header(other))])
    await header(page).fill('An island')
    await expect(header(other)).toHaveValue('An island')
    await header(page).press('Home')
    await header(other).press('End')
    await Promise.all([page.keyboard.insertText('Visit '), other.keyboard.insertText(' garden')])
    for (const user of [page, other]) await expect(header(user)).toHaveValue('Visit An island garden')
    await ready(headline(page))
    await headline(page).fill('Summer by the sea')
    await save(other)
    await page.goto('/admin')
    await other.goto('/admin')
    await open(page, url)
    await expect(title(page)).toHaveValue('Coastal gardens 🌱')
    await expect(header(page)).toHaveValue('Visit An island garden')
    await expect(headline(page)).toHaveValue('Summer by the sea')
  })
})
