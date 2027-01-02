import { test, expect } from '../../test-support/setupAuth'
import { caretTo, entrySaved, syncLV, workStored } from '../../utils'

// A colleague deletes the block that one writes in, and saves. It goes, one is told who
// did it, and puts it back where it was with what one had written, to go on writing. What
// else can leave a block out, and two who put it back, are in `deleted_under_hands_test.exs`.
test.describe('A block that goes while one writes in it', () => {
  test.setTimeout(120000)

  const roots = page => page.locator('.entry-block')
  const openBoth = async (ann, bo) => {
    const data = { count: 1, modules: ['Rich Text Article', 'Styled Header'] }
    const response = await ann.request.post('/e2e/drafts/long-page', { data })
    expect(response.ok(), await response.text()).toBe(true)
    const url = '/admin/pages/update/' + (await response.json()).id
    for (const page of [ann, bo]) {
      await page.goto(url)
      await syncLV(page)
      await expect(roots(page)).toHaveCount(3)
    }
    return url
  }
  const text = page => page.locator('[data-tiptap-type="block"] .tiptap-target [contenteditable]')
  const write = async (page, words, pace) => {
    await page.locator('[data-tiptap-type="block"] .tiptap-activate').click()
    const input = page.locator('[data-tiptap-type="block"] [contenteditable=true]')
    await expect(input).toBeFocused()
    await page.keyboard.press(caretTo.end)
    await page.keyboard.type(words, pace)
  }
  // What deletes the block, in the menu it is in
  const deletion = async page => {
    const menu = roots(page).nth(1).locator('.block-action-dropdown').first()
    await menu.getByRole('button', { name: 'More actions', exact: true }).click()
    return menu.locator('.block-action-dropdown-content').getByRole('button', { name: 'Delete', exact: true })
  }
  const saveAndStay = async page => {
    const saved = entrySaved(page)
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await saved
    await syncLV(page)
  }

  test('is put back once its deletion is saved, and is written on in', async ({ page: ann, secondUserPage: bo }) => {
    const url = await openBoth(ann, bo)
    await write(ann, ', and more')
    await expect(text(bo)).toHaveText('Article content goes here, and more')

    await (await deletion(bo)).click()
    const notice = ann.getByTestId('taken-out')
    await expect(notice).toContainText('deleted the block you were writing in')
    await saveAndStay(bo)
    await expect(roots(ann)).toHaveCount(2)
    await expect(notice).toContainText('Your text is kept.')

    await notice.getByRole('button', { name: 'Put it back', exact: true }).click()
    await expect(notice).toHaveCount(0)
    for (const page of [ann, bo]) {
      await expect(roots(page)).toHaveCount(3)
      await expect(roots(page).nth(1).locator('[data-tiptap-type="block"]')).toHaveCount(1)
      await expect(text(page)).toHaveText('Article content goes here, and more')
    }

    await write(ann, ' after')
    await expect(text(bo)).toHaveText('Article content goes here, and more after')
    await workStored(ann)
    await saveAndStay(ann)
    await ann.goto(url)
    await syncLV(ann)
    await expect(roots(ann)).toHaveCount(3)
    await expect(roots(ann).nth(1).locator('[data-tiptap-type="block"] [contenteditable]')).toHaveText('Article content goes here, and more after')
    await expect(ann.locator('.draft-recovery-notice')).toHaveCount(0)
  })

  // She doesn't stop, so her last words are in her page alone when the block goes
  for (const who of ['she puts it back', 'he takes it back']) {
    test(`comes back with what was being written as it went, when ${who}`, async ({ page: ann, secondUserPage: bo }) => {
      await openBoth(ann, bo)
      const remove = await deletion(bo)
      await expect(remove).toBeVisible()
      await ann.evaluate(() => {
        const last = () => {
          const input = document.querySelector('[data-tiptap-type="block"] [contenteditable=true]')
          if (input) window.lastWritten = input.innerText
        }
        new MutationObserver(last).observe(document.body, { childList: true, subtree: true, characterData: true })
      })
      const went = text(ann).filter({ hasText: 'look out' }).waitFor().then(() => remove.click())
      await write(ann, ', and the windows look out on the water, all day long and into the night', { delay: 60 })
      await went
      const notice = ann.getByTestId('taken-out')
      await expect(notice).toContainText('Your text is kept.')
      await expect(roots(ann)).toHaveCount(2)
      const written = await ann.evaluate(() => window.lastWritten)
      expect(written).toContain('windows look out')

      if (who.startsWith('she')) await notice.getByRole('button', { name: 'Put it back', exact: true }).click()
      else await bo.getByTestId('block-bin').getByRole('button', { name: 'Undo' }).click()
      for (const page of [ann, bo]) await expect(text(page)).toHaveText(written)
      await expect(ann.locator('.draft-recovery-notice')).toHaveCount(0)
      await workStored(ann)
      await saveAndStay(ann)
      await expect(ann.locator('.draft-recovery-notice')).toHaveCount(0)
    })
  }
})
