import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// One editor with an entry open in two tabs: one tab edits at a time
// (`BrandoAdmin.LiveView.Form.Tabs`). Every page of a context is a tab of the
// same editor, with a sessionStorage, and so a tab id, of its own. Handing
// editing over and back, a closed tab and an upload finishing in a tab that
// edits no more are in one_tab_per_user_test.exs.

async function project(page, title) {
  const slug = title.toLowerCase().replaceAll(' ', '-')
  const client = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Client',
      attributes: { name: `${title} client`, slug: `${slug}-client`, status: 'published', language: 'en' },
      creator_id: 1,
      fields: ['id'],
    },
  })
  expect(client.ok(), await client.text()).toBeTruthy()

  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'E2eProject.Projects.Project',
      attributes: {
        title,
        slug,
        client_id: (await client.json()).id,
        introduction: '<p>Opened in two tabs.</p>',
        status: 'draft',
        language: 'en',
      },
      creator_id: 1,
      fields: ['id'],
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()
  return `/admin/projects/projects/update/${id}`
}

const notice = page => page.getByTestId('tab-notice')
const title = page => page.getByLabel('Title', { exact: true })
const mainForm = page => page.locator('form.main-form')

async function open(page, url) {
  await page.goto(url)
  await syncLV(page)
}

async function editHere(page) {
  await notice(page).getByRole('button', { name: 'Edit here' }).click()
  await expect(notice(page)).toBeHidden()
  await expect(mainForm(page)).not.toHaveAttribute('inert')
}

// A duplicated tab, or a window a script opens, copies sessionStorage and
// with it the tab id: it is another tab all the same.
test('a copy of a tab is another tab', async ({ page }) => {
  const url = await project(page, 'Copied tab')
  await open(page, url)
  const [copy] = await Promise.all([
    page.waitForEvent('popup'),
    page.evaluate(href => window.open(href, '_blank'), url),
  ])
  await syncLV(copy)
  await expect(notice(copy)).toContainText('You have this entry open in another tab')
  await expect(notice(page)).toBeHidden()
  await copy.close()
})

test('a tab that comes back with offline edits after another took over makes a recovery copy, not a save', async ({
  page,
}) => {
  const url = await project(page, 'Offline tab')
  const first = await page.context().newPage()
  await routeLiveSocket(first)
  await open(first, url)
  await open(page, url)
  await expect(notice(page)).toBeVisible()

  // The first tab loses its connection and is typed into meanwhile
  await dropConnection(first)
  await title(first).fill('Typed while offline')
  await expect(notice(page)).toContainText('The other tab was closed')

  await editHere(page)

  // Its old process is gone: it comes back as a tab beside the one that edits
  await restoreConnection(first)
  await expect(notice(first)).toContainText('You have this entry open in another tab')
  await expect(mainForm(first)).toHaveAttribute('inert')

  // The editing tab offers the copy; nothing was applied or saved
  await expect(page.getByTestId('draft-notice')).toBeVisible({ timeout: 15000 })
  await expect(title(page)).toHaveValue('Offline tab')
  await page.getByRole('button', { name: 'Review recovery copy' }).click()
  await expect(page.getByTestId('draft-panel')).toContainText('Typed while offline')

  await first.close()
})
