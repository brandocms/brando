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
  await expect(mainForm(page)).not.toHaveAttribute('data-closed')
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
  await expect(mainForm(first)).toHaveAttribute('data-closed')

  // The editing tab offers the copy; nothing was applied or saved
  await expect(page.getByTestId('draft-notice')).toBeVisible({ timeout: 15000 })
  await expect(title(page)).toHaveValue('Offline tab')
  await page.getByRole('button', { name: 'Have a look' }).click()
  await expect(page.getByTestId('draft-panel')).toContainText('Typed while offline')

  await first.close()
})

// What is in the tab that only shows can be read and copied. Nothing goes in, and a letter
// is no shortcut there ("g" then "a" goes to the Assistant).
test('a tab that only shows takes no letter, and its text can be copied', async ({ page }) => {
  const url = await project(page, 'Shown tab')
  const shows = await page.context().newPage()
  await open(page, url)
  await open(shows, url)
  await expect(mainForm(shows)).toHaveAttribute('data-closed')

  await title(shows).click()
  await shows.keyboard.type('gas')
  await expect(title(shows)).toHaveValue('Shown tab')
  await shows.keyboard.press('ControlOrMeta+a')
  expect(await title(shows).evaluate(input => input.value.slice(input.selectionStart, input.selectionEnd))).toBe('Shown tab')

  // Beside a text, in the text and on a control
  const introduction = mainForm(shows).locator('.ProseMirror').first()
  await expect(introduction).toHaveAttribute('contenteditable', 'false')
  await introduction.click()
  await shows.keyboard.type('gas')
  await mainForm(shows).getByText('Introduction', { exact: true }).click()
  await shows.keyboard.type('gas')
  const fullCase = mainForm(shows).getByLabel('Full case')
  const checked = await fullCase.isChecked()
  await mainForm(shows).locator('.field-wrapper', { has: shows.getByLabel('Full case') }).locator('.switch').click()
  await shows.keyboard.type('gas')
  await syncLV(shows)
  expect(new URL(shows.url()).pathname).toBe(url)
  expect(await fullCase.isChecked()).toBe(checked)
  await expect(introduction).toHaveText('Opened in two tabs.')

  // A letter that is composed can't be held back on its way in
  await title(shows).click()
  const keyboard = await shows.context().newCDPSession(shows)
  await keyboard.send('Input.imeSetComposition', { text: 'é', selectionStart: 1, selectionEnd: 1 })
  await keyboard.send('Input.insertText', { text: 'é' })
  await expect(title(shows)).toHaveValue('Shown tab')

  // What its toolbar opens can be closed
  const meta = shows.locator('[id$="-meta-drawer"]')
  for (const close of [meta.locator('.drawer-close-button'), shows.locator('[id$="-meta-drawer"] + .media-drawer-backdrop')]) {
    await shows.locator('.form-tool-meta').click()
    await expect(meta).toBeVisible()
    await close.click({ position: { x: 5, y: 5 } })
    await expect(meta).toBeHidden()
  }

  // Editing there again, it is an ordinary form
  await editHere(shows)
  await title(shows).fill('Edited here')
  await introduction.click()
  await shows.keyboard.press('End')
  await shows.keyboard.type(' Or three.')
  await syncLV(shows)
  await expect(title(page)).toHaveValue('Edited here')
  await expect(mainForm(page).locator('.ProseMirror').first()).toHaveText('Opened in two tabs. Or three.')
  await shows.close()
})
