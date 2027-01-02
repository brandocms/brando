import { test, expect } from '../../test-support/setupAuth'
import { syncLV, entrySaved, routeLiveSocket, dropConnection, restoreConnection, workStored } from '../../utils'

// Blocks that aren't saved, through a lost connection: the server has them, and
// the page holds what it typed until it hears that it is stored
// (`assets/src/Presence/unstored.js`). Many blocks, the ones a page doesn't
// show and what a colleague did meanwhile are in offline-typing.spec.js and
// unsaved_blocks_test.exs.
test.describe('Block recovery', () => {
  test.setTimeout(90000)

  const headers = page => page.locator('.header-block textarea')
  const title = page => page.getByLabel('Title', { exact: true })
  
  const addHeader = async (page, text) => {
    const count = await headers(page).count()
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
    await page.getByRole('button', { name: 'Styled Header' }).click()
    await expect(headers(page)).toHaveCount(count + 1)
    await syncLV(page)
    await headers(page).nth(count).fill(text)
  }

  const createUnsavedBlock = async (page, { name, uri, text }) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await title(page).fill(name)
    await page.getByLabel('URI').fill(uri)
    await addHeader(page, text)
  }

  // The first save of a new entry patches the form to it, with the same hooks
  const saveAndContinue = async page => {
    const saved = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
    await saved
    await syncLV(page)
  }

  test('a new block comes back with what was typed in it while the connection was gone', async ({ page }) => {
    await routeLiveSocket(page)
    await createUnsavedBlock(page, { name: 'Lost connection', uri: 'lost-connection', text: 'Typed online' })
    await syncLV(page)

    await dropConnection(page)
    await headers(page).fill('Typed offline')
    await title(page).focus()
    await title(page).fill('Lost connection, on')
    await restoreConnection(page)

    await expect(page.locator('.entry-block')).toHaveCount(1)
    await expect(headers(page)).toHaveValue('Typed offline')
    await expect(title(page)).toHaveValue('Lost connection, on')
    await expect(page.locator('.draft-pending')).toHaveCount(0)
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)

    await saveAndContinue(page)
    await page.reload()
    await expect(headers(page)).toHaveValue('Typed offline')
    await expect(title(page)).toHaveValue('Lost connection, on')
  })

  test('a new entry that is saved and left open keeps what is typed in it while offline', async ({ page }) => {
    await routeLiveSocket(page)
    await createUnsavedBlock(page, { name: 'Saved and open', uri: 'saved-and-open', text: 'One' })
    await addHeader(page, 'Two')
    await addHeader(page, 'Three')
    await saveAndContinue(page)

    await dropConnection(page)
    await title(page).fill('Saved and open, offline')
    const typed = ['One, offline', 'Two, offline', 'Three, offline']
    for (const [n, text] of typed.entries()) await headers(page).nth(n).fill(text)
    await expect(page.locator('.draft-pending')).toHaveCount(1)
    await restoreConnection(page)

    const isThere = async () => {
      await expect(title(page)).toHaveValue('Saved and open, offline')
      await expect(headers(page)).toHaveCount(3)
      for (const [n, text] of typed.entries()) await expect(headers(page).nth(n)).toHaveValue(text)
    }
    await isThere()
    await expect(page.locator('.draft-pending')).toHaveCount(0)
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)
    await saveAndContinue(page)
    await page.reload()
    await isThere()
  })

  test('typing the server has stored without the page hearing of it is there once', async ({ page }) => {
    const socket = await routeLiveSocket(page)
    await createUnsavedBlock(page, { name: 'Lost answer', uri: 'lost-answer', text: 'First' })
    await workStored(page)

    // Nothing the server says reaches the page from here on
    socket.deafen()
    await headers(page).fill('First and last')
    await expect.poll(async () => {
      const response = await page.request.post('/e2e/drafts/media-state', { data: { schema: 'page', entry_id: 'new' } })
      return JSON.stringify((await response.json()).drafts)
    }, { timeout: 15000 }).toContain('First and last')
    await expect(page.locator('.draft-pending')).toHaveCount(1)
    await dropConnection(page)
    await restoreConnection(page)

    await expect(page.locator('.entry-block')).toHaveCount(1)
    await expect(headers(page)).toHaveValue('First and last')
    await expect(page.locator('.draft-pending')).toHaveCount(0)
  })

  test('all that is typed after a first save whose answer never came is on offer in the entry', async ({ page }) => {
    const socket = await routeLiveSocket(page)
    await createUnsavedBlock(page, { name: 'Lost first save', uri: 'lost-first-save', text: 'One' })
    await addHeader(page, 'Two')
    await workStored(page)

    // The server writes the entry, and the page hears nothing of it
    const written = socket.deafenAfter('b:submit', '/update/')
    await page.keyboard.press('ControlOrMeta+s')
    await written
    await dropConnection(page)
    await title(page).fill('Lost first save, offline')
    await page.getByLabel('URI').fill('lost-first-save-offline')
    await headers(page).nth(1).fill('Two, offline')
    await restoreConnection(page)

    await expect(page).toHaveURL(/\/pages\/update\//, { timeout: 30000 })
    await syncLV(page)
    await expect(headers(page)).toHaveCount(2)
    await expect(title(page)).toHaveValue('Lost first save')
    await expect(page.locator('.draft-pending')).toHaveCount(0)
    await page.getByTestId('draft-notice').getByRole('button', { name: 'Have a look' }).click()
    const panel = page.getByTestId('draft-panel')
    for (const text of ['Lost first save, offline', 'lost-first-save-offline', 'Two, offline']) {
      await expect(panel).toContainText(text)
    }
    await panel.getByRole('button', { name: 'Bring it back' }).click()

    const isThere = async () => {
      await expect(title(page)).toHaveValue('Lost first save, offline')
      await expect(page.getByLabel('URI')).toHaveValue('lost-first-save-offline')
      await expect(headers(page).nth(0)).toHaveValue('One')
      await expect(headers(page).nth(1)).toHaveValue('Two, offline')
    }
    await isThere()
    await syncLV(page)
    await saveAndContinue(page)
    await page.reload()
    await isThere()
  })

  test('a reload opens a new form and offers the block', async ({ page }) => {
    await createUnsavedBlock(page, { name: 'Reloaded', uri: 'reloaded', text: 'Before the reload' })
    await workStored(page)
    await page.reload()
    await syncLV(page)
    await expect(page.locator('.entry-block')).toHaveCount(0)
    await expect(page.getByTestId('draft-notice')).toBeVisible()
  })

  test('the buttons stay in sight under a long text that is on offer, and the faces in the corner leave them free', async ({ page }) => {
    const text = Array.from({ length: 80 }, (_, line) => `Line ${line}`).join('\n')
    await createUnsavedBlock(page, { name: 'Long', uri: 'long', text })
    await workStored(page)
    await page.reload()
    await syncLV(page)
    await page.getByTestId('draft-notice').getByRole('button', { name: 'Have a look' }).click()
    const panel = page.getByTestId('draft-panel')
    const back = panel.getByRole('button', { name: 'Bring it back' })
    await expect(panel).toContainText('Line 79')
    await expect(back).toBeInViewport({ ratio: 1 })
    const [button, faces] = await Promise.all([back, page.locator('.presences')].map(el => el.boundingBox()))
    expect(button.y + button.height).toBeLessThanOrEqual(faces.y)

    await page.setViewportSize({ width: 390, height: 844 })
    await expect(back).toBeInViewport({ ratio: 1 })
  })

  test('what was typed in one entry never reaches another', async ({ page }) => {
    await createUnsavedBlock(page, { name: 'Entry A', uri: 'entry-a', text: 'In A' })
    await saveAndContinue(page)

    // Left while offline, with typing the page still holds
    await page.evaluate(() => window.liveSocket.disconnect())
    await expect(page.locator('.phx-connected').first()).toBeHidden({ timeout: 15000 })
    await headers(page).fill('Typed in A offline')
    page.once('dialog', dialog => dialog.accept())
    await createUnsavedBlock(page, { name: 'Entry B', uri: 'entry-b', text: 'In B' })
    await saveAndContinue(page)

    await page.evaluate(() => window.liveSocket.disconnect())
    await expect(page.locator('.phx-connected').first()).toBeHidden({ timeout: 15000 })
    await page.evaluate(() => window.liveSocket.connect())
    await syncLV(page)
    await expect(page.locator('.entry-block')).toHaveCount(1)
    await expect(headers(page)).toHaveValue('In B')
    await expect(title(page)).toHaveValue('Entry B')
  })
})
