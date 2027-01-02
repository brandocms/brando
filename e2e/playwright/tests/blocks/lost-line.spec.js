import { test, expect } from '../../test-support/setupAuth'
import { hangingLine } from '../../test-support/latency'
import { caretTo, entrySaved, syncLV, routeLiveSocket, dropConnection, allowConnection } from '../../utils'

// The line to the server goes without anybody being told, or the server is there and takes
// nobody in. The page connects again, and its editor goes on writing.
test.describe('A page without a line', () => {
  test.setTimeout(120000)
  test.use({ viewport: { width: 1440, height: 1800 } })

  const openPage = async (page, { colleague, modules = ['Rich Text Article'] } = {}) => {
    const pages = [page, colleague].filter(Boolean)
    const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 3, modules } })
    expect(response.ok(), await response.text()).toBe(true)
    const url = `/admin/pages/update/${(await response.json()).id}`
    for (const page of pages) {
      await page.goto(url)
      await syncLV(page)
      await page.evaluate(() => { window.sameDocument = true })
    }
    return url
  }
  const sameDocument = page => page.evaluate(() => window.sameDocument === true)
  const title = page => page.getByLabel('Title', { exact: true })
  const text = page => page.locator('[data-tiptap-type="block"] [contenteditable]').first()
  const headings = page => page.locator('.header-block textarea').evaluateAll(inputs => inputs.map(({ value }) => value))
  const told = 'No connection. What you write is kept here until it is back.'
  const says = page => page.locator('.toast', { hasText: told })
  const save = async page => {
    const written = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    await written
  }

  // Toasts are hidden in the suite (`setupAuth.js`): what they say is there all the same
  test('says so, keeps what is written, and has all of it stored when the line is back', async ({ page }) => {
    const line = await hangingLine(page)
    await page.clock.install()
    const url = await openPage(page)
    await title(page).fill('Ferry, before')
    await syncLV(page)

    line.hang()
    await title(page).fill('Ferry, in the gap')
    await page.clock.runFor(2000)
    await expect(says(page)).toHaveCount(0)
    await page.clock.runFor(8000)
    await expect(says(page)).toHaveCount(1)
    await expect(page.locator('.form-save-details').getByText(told)).toBeVisible()

    await page.locator('[data-tiptap-type="block"] .tiptap-activate').first().click()
    await expect(text(page)).toBeFocused()
    await page.clock.runFor(100)
    await page.keyboard.press(caretTo.end)
    await page.keyboard.type(' on the way')
    // Nothing that looks like a save
    await page.keyboard.press('ControlOrMeta+s')
    await page.getByTestId('submit').click()
    await expect(says(page)).toHaveCount(1)
    await text(page).focus()

    // LiveView gives up after 30 seconds, and the socket a while after that
    await page.clock.runFor(45000)
    await page.keyboard.type(' home')
    line.release()
    await expect(page.locator('.draft-pending')).toHaveCount(0, { timeout: 30000 })
    await expect(says(page)).toHaveCount(0)
    await expect(page.locator('.draft-offline')).toHaveCount(0)
    expect(await sameDocument(page)).toBe(true)
    await page.keyboard.type('!')
    await syncLV(page)
    await save(page)
    await page.goto(url)
    await syncLV(page)
    await expect(title(page)).toHaveValue('Ferry, in the gap')
    await expect(text(page)).toHaveText('Article content goes here on the way home!')
  })

  const dragLastToTop = async page => {
    const handle = await page.locator('.entry-block').nth(2).locator('.sort-handle').first().boundingBox()
    const first = await page.locator('.entry-block').first().boundingBox()
    await page.mouse.move(handle.x + 5, handle.y + 5)
    await page.mouse.down()
    await page.clock.runFor(200)
    await page.mouse.move(first.x + 200, first.y + 8, { steps: 20 })
    await expect(page.locator('.entry-block').first()).toHaveClass(/is-sorting/)
    await page.mouse.up()
  }
  // Nobody answers what the page asks beside its socket either
  const quiet = (page, url) => page.route(url, route => route.request().method() === 'HEAD' ? route.abort() : route.fallback())
  const notMoved = page => page.locator('.toast', { hasText: 'The block was not moved, as the connection was lost.' })

  test('has a block that was dragged where it was put, once the line answers', async ({ page }) => {
    const line = await hangingLine(page)
    await page.clock.install()
    await openPage(page)
    const before = await headings(page)
    line.hang()
    await dragLastToTop(page)
    await page.clock.runFor(10000)
    line.release()
    await expect(says(page)).toHaveCount(0)
    await syncLV(page)
    expect(await headings(page)).toEqual([before[2], before[0], before[1]])
    await expect(notMoved(page)).toHaveCount(0)
  })

  // What a colleague has done there since stays as it is
  test('puts a block back whose drag had no answer, and says so', async ({ page: ann, secondUserPage: bo }) => {
    const line = await hangingLine(ann)
    await ann.clock.install()
    await bo.clock.install()
    await quiet(ann, await openPage(ann, { colleague: bo }))
    const before = await headings(ann)
    line.hang()
    await dragLastToTop(ann)
    expect(await headings(ann)).toEqual([before[2], before[0], before[1]])
    await ann.clock.runFor(45000)
    await dragLastToTop(bo)
    await syncLV(bo)
    const after = await headings(bo)
    line.release()
    await expect(says(ann)).toHaveCount(0, { timeout: 30000 })
    await expect.poll(() => headings(ann)).toEqual(after)
    await expect(notMoved(ann)).toHaveCount(0)

    line.hang()
    await dragLastToTop(ann)
    await ann.clock.runFor(45000)
    line.release()
    await expect(notMoved(ann)).toHaveCount(1, { timeout: 30000 })
    for (const page of [ann, bo]) expect(await headings(page)).toEqual(after)
  })

  // It is dropped when the connection has to be made again, and the server can have had it
  for (const when of ['on its way', 'chosen without a line']) {
    test(`says that it isn't certain of a picture ${when}, which can be chosen again`, async ({ page }) => {
      const line = await hangingLine(page)
      await page.clock.install()
      await openPage(page, { modules: ['Single Image with Caption'] })
      const picture = page.locator('.picture-block')
      const choose = () => picture.locator('.file-input').first().setInputFiles('./fixtures/image.jpg')
      if (when === 'on its way') {
        await choose()
        await expect(page.locator('#brando-upload-manager-lv .upload-item')).toHaveCount(1)
        line.hang()
      } else {
        line.hang()
        await choose()
      }
      await page.clock.runFor(60000)
      expect(await sameDocument(page)).toBe(true)
      line.release()
      const uncertain = page.locator('.toast', { hasText: "It isn't certain that the file came up. Look before you choose it again." })
      await expect(uncertain).toHaveCount(1, { timeout: 30000 })
      await syncLV(page, 30000)
      await choose()
      await expect(picture.locator('img')).toBeVisible({ timeout: 30000 })
    })
  }

  // As one that is stopping, or that stands in front of one that has
  test.describe('whose server takes it in no more', () => {
    const open = async (page, opts) => {
      const socket = await routeLiveSocket(page)
      await page.clock.install()
      const url = await openPage(page, opts)
      return { socket, url }
    }

    for (const [answer, anew] of [['abort', false], [502, false], [200, true]]) {
      test(`is ${anew ? 'loaded anew' : 'the same when it is back'}, where the server answers ${answer}`, async ({ page }) => {
        const { socket, url } = await open(page)
        await page.route(url, route => {
          if (route.request().method() !== 'HEAD') return route.fallback()
          return answer === 'abort' ? route.abort() : route.fulfill({ status: answer })
        })
        await dropConnection(page)
        socket.refuseJoins(true)
        allowConnection(page)
        await page.clock.runFor(3000)
        if (anew) {
          const loaded = page.waitForEvent('load')
          await page.clock.runFor(12000)
          await loaded
          socket.refuseJoins(false)
          await syncLV(page, 30000)
        } else {
          await page.clock.runFor(30000)
          await expect(says(page)).toHaveCount(1)
          socket.refuseJoins(false)
          await page.clock.runFor(12000)
          await syncLV(page, 30000)
          await expect(says(page)).toHaveCount(0)
        }
        expect(await sameDocument(page)).toBe(!anew)
      })
    }

    const over = "The server can't open this page again. Copy what you have written before you load it anew."
    const saysOver = page => page.locator('.toast', { hasText: over })

    test('keeps what is written in it, and says so, until the server will', async ({ page }) => {
      const { socket } = await open(page, { modules: ['Single Image with Caption'] })
      await dropConnection(page)
      await title(page).fill('Written meanwhile')
      socket.refuseJoins(true)
      allowConnection(page)
      await page.clock.runFor(40000)
      await expect(saysOver(page)).toHaveCount(1)
      await expect(page.locator('.form-save-details').getByText(over)).toBeVisible()
      await expect(page.locator('.form-save-details').getByText(told)).toBeHidden()
      await expect(says(page)).toHaveCount(0)
      // Nothing that looks like a save
      await page.keyboard.press('ControlOrMeta+s')
      await expect(saysOver(page)).toHaveCount(1)
      await expect(page.locator('.draft-pending')).toHaveCount(1)
      await title(page).selectText()
      expect(await title(page).evaluate(el => el.value.slice(el.selectionStart, el.selectionEnd))).toBe('Written meanwhile')

      socket.refuseJoins(false)
      await page.clock.runFor(12000)
      await syncLV(page, 30000)
      await expect(saysOver(page)).toHaveCount(0)
      await expect(page.locator('.draft-pending')).toHaveCount(0)
      expect(await sameDocument(page)).toBe(true)
      await expect(title(page)).toHaveValue('Written meanwhile')
      // LiveView had given up the upload manager, which is beside the page
      await page.locator('.picture-block .file-input').first().setInputFiles('./fixtures/image.jpg')
      await expect(page.locator('.picture-block img')).toBeVisible({ timeout: 30000 })
    })

    // The login has ended, or the entry is deleted for good. (One in the trash can be written on in.)
    const gone = {
      'who is logged out': page => page.context().clearCookies(),
      'whose entry is gone': async (page, id) => {
        const response = await page.request.post('/e2e/drafts/delete-page', { data: { id } })
        expect(response.ok(), await response.text()).toBe(true)
      },
    }
    for (const [what, ends] of Object.entries(gone)) for (const writes of [true, false]) {
      test(`${writes ? 'stays with what is written in it' : 'goes, with nothing in it'}, for one ${what}`, async ({ page }) => {
        const { url } = await open(page)
        await dropConnection(page)
        if (writes) await title(page).fill('Written meanwhile')
        await ends(page, url.split('/').at(-1))
        allowConnection(page)
        await page.clock.runFor(12000)
        if (!writes) return await expect(page).not.toHaveURL(url)
        await expect(saysOver(page)).toHaveCount(1)
        expect(await sameDocument(page)).toBe(true)
        await expect(title(page)).toHaveValue('Written meanwhile')
        const asked = page.waitForEvent('dialog')
        // Toasts are hidden here
        saysOver(page).locator('button', { hasText: 'Load it anew' }).dispatchEvent('click')
        const dialog = await asked
        expect(dialog.message()).toContain('have not reached recovery storage')
        await dialog.accept()
        await expect(page).not.toHaveURL(url)
      })
    }
  })
})
