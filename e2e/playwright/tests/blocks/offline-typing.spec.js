import { test, expect } from '../../test-support/setupAuth'
import { syncLV, entrySaved, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// A long entry whose connection drops while its editor types. The page sends
// each input by where it is in the entry, so it makes no difference whether
// its block is still on the page, or was never saved.

const longPage = async (page, count) => {
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count } })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  const { id } = await response.json()
  await page.goto(`/admin/pages/update/${id}`)
  await expect(page.locator('.header-block textarea')).toHaveCount(count, { timeout: 30000 })
  await syncLV(page)
}

const save = async page => {
  const saved = entrySaved(page)
  await page.keyboard.press('ControlOrMeta+s')
  await saved
  await page.reload()
}

const values = locator => locator.evaluateAll(inputs => inputs.map(input => input.value))

const addBlock = async (page, namespace, module) => {
  await page.getByRole('button', { name: namespace, exact: true }).click()
  await expect(page.locator('.module-picker-namespace.active')).toContainText(namespace)
  await page.getByRole('button', { name: module }).click()
}

test('typing in every one of 41 blocks while offline is in each of them, once', async ({ page }) => {
  test.setTimeout(180000)
  await longPage(page, 40)
  const headings = page.locator('.header-block textarea')

  // The last block is new, and has a new one in it
  await page.getByRole('button', { name: 'Add block' }).last().click()
  await addBlock(page, 'COPY PASTE TEST', 'Team Section')
  const team = page.locator('[data-module-multi="true"]')
  await expect(team).toHaveCount(1)
  await team.locator('.block-plus').last().click()
  await addBlock(page, 'COPY PASTE TEST', /^Team Member\b/)
  const member = team.locator('.block-children [data-uid]').first().locator('.block-vars').getByLabel('Name')
  await expect(member).toBeVisible()
  await syncLV(page)

  await dropConnection(page)
  await headings.evaluateAll(inputs => inputs.forEach((input, n) => {
    input.value = `Offline ${n + 1}`
    input.dispatchEvent(new Event('input', { bubbles: true }))
  }))
  await member.fill('Offline member')

  // The page lets go of a block it has scrolled past, with typing in it
  await headings.nth(20).evaluate(input => input.closest('.entry-block').remove())
  await expect(headings).toHaveCount(39)
  await restoreConnection(page)

  const typed = Array.from({ length: 40 }, (_, n) => `Offline ${n + 1}`)
  await expect(headings).toHaveCount(40)
  await expect.poll(() => values(headings), { timeout: 30000 }).toEqual(typed)
  await expect(member).toHaveValue('Offline member')
  await expect(page.locator('.draft-pending')).toHaveCount(0)
  await expect(page.getByTestId('draft-notice')).toHaveCount(0)

  await save(page)
  await expect(headings).toHaveCount(40, { timeout: 30000 })
  expect(await values(headings)).toEqual(typed)
  await expect(member).toHaveValue('Offline member')
})

test('a row taken out while offline stays out, and typing in another is in that one', async ({ page }) => {
  test.setTimeout(90000)
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client',
      attributes: {
        name: 'Offline rows', slug: 'offline-rows', status: 'draft', language: 'en',
        inline_rows: ['A', 'B', 'C'].map((title, sequence) => ({ title, sequence, status: 'draft' })),
      },
      creator_id: 1, fields: ['id'],
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await routeLiveSocket(page)
  await page.goto(`/admin/projects/clients/update/${(await response.json()).id}`)
  await syncLV(page)
  const open = async () => {
    await page.getByRole('button', { name: 'Inline fields' }).click()
    await syncLV(page)
  }
  await open()
  const rows = page.locator('.subform--table .subform-table-body > .subform-entry')
  const titles = rows.locator('input[name$="[title]"]')
  await expect.poll(() => values(titles)).toEqual(['A', 'B', 'C'])

  await dropConnection(page)
  await rows.first().getByRole('button', { name: 'Remove entry' }).click()
  await titles.last().fill('C, offline')
  await restoreConnection(page)

  await expect.poll(() => values(titles), { timeout: 15000 }).toEqual(['B', 'C, offline'])
  await save(page)
  await syncLV(page)
  await open()
  await expect.poll(() => values(titles)).toEqual(['B', 'C, offline'])
})
