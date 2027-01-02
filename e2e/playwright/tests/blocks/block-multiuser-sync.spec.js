import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { syncLV, awaitBlockDebounce, awaitBlockShip, caretTo, entrySaved } from '../../utils'

// Multi-user block sync: two logged-in users (two browser contexts sharing
// one sandbox session) editing the same entry.
//
// Guarantees under test:
// * B's untouched save includes A's shipped edit instead of clobbering it
// The same from a create form kept open after its save, a late joiner's
// state, and a child's delete reaching B are in `block_multiuser_sync_test.exs`.
//
// Edits reaching the other editor as they are typed are in
// `field-presence.spec.js`; a late joiner seeing unsaved edits and an added
// block, in `edit_session_live_test.exs` and `test/brando/edit_session_test.exs`.
test.describe('Multi-user block sync', () => {
  test.setTimeout(120000)

  const createEntryWithTwoHeaders = async (page, title, uri) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill(title)
    await page.getByLabel('URI').fill(uri)

    const addHeader = async (textIndex, text) => {
      await page.getByRole('button', { name: 'Add block' }).last().click()
      await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
      await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
      await page.getByRole('button', { name: 'Styled Header' }).click()
      await syncLV(page)
      const ta = page.locator('.header-block textarea').nth(textIndex)
      await ta.fill(text)
      await ta.blur()
      await syncLV(page)
    }

    await addHeader(0, 'Alpha')
    await addHeader(1, 'Beta')

    // save and continue editing (A stays on the patched create form)
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
    await syncLV(page)
    // The redirect remounts the form, so `syncLV` alone can return before the
    // block editor is back. Wait for the blocks themselves rather than for 750ms.
    await expect(page.locator('.header-block textarea').nth(1)).toHaveValue('Beta', {
      timeout: 15000,
    })

    return new URL(page.url()).pathname
  }

  // A page with one Rich Text Article (TipTap text ref), persisted via
  // save-and-continue so A stays on the armed update form.
  const createEntryWithTextBlock = async (page, title, uri) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await page.getByLabel('Title', { exact: true }).fill(title)
    await page.getByLabel('URI').fill(uri)

    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
    await page.getByRole('button', { name: 'Rich Text Article' }).click()
    await syncLV(page)

    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
    await syncLV(page)
    await expect(
      page.locator('[data-tiptap-type="block"] .tiptap-target [contenteditable]').first()
    ).toBeVisible({ timeout: 15000 })

    return new URL(page.url()).pathname
  }

  const editTipTap = async (page, text) => {
    const editor = page.locator('[data-tiptap-type="block"] .tiptap-target [contenteditable]').first()
    await editor.click()
    await expect(editor).toHaveAttribute('contenteditable', 'true')
    await expect(editor).toBeFocused()
    await page.keyboard.press('ControlOrMeta+a')
    await page.keyboard.type(text)
    await awaitBlockDebounce(page) // tiptap → hidden input mirror → debounce flush → op
  }

  for (const activateReceiver of [false, true]) {
    test(`A's tiptap edit reaches B's ${activateReceiver ? 'editor' : 'dormant preview'} and survives B's save`, async ({
      page,
      secondUserPage,
    }) => {
      const entryUrl = await createEntryWithTextBlock(page, 'Multiuser TipTap Live', 'multiuser-tiptap-live')

      await page.goto(entryUrl)
      await syncLV(page)
      await secondUserPage.goto(entryUrl)
      await syncLV(secondUserPage)
      await expect(secondUserPage.locator('[data-tiptap-type="block"] .tiptap-target [contenteditable]').first()).toContainText(
        'Article content goes here'
      )

      if (activateReceiver) {
        await secondUserPage.locator('[data-tiptap-type="block"] .tiptap-activate').first().click()
        await expect(secondUserPage.locator('[data-tiptap-type="block"] [contenteditable=true]').first()).toBeFocused()
        // Release the block without locking a field that A needs next.
        await secondUserPage.getByLabel('URI', { exact: true }).click()
        await awaitBlockShip(secondUserPage)
      }

      await editTipTap(page, 'Rewritten live by A')
      // stage 1: A's editor mirrored into A's hidden input (op committed)
      await expect(page.locator('[data-tiptap-type="block"] .tiptap-text').first()).toHaveValue(/Rewritten live by A/, {
        timeout: 3000,
      })

      // blur to something outside the blocks
      await page.getByLabel('Title', { exact: true }).click()
      await awaitBlockShip(page) // settle → ship → B applies + remounts

      // stage 2: the ship reached B's store and patched B's hidden input
      await expect(secondUserPage.locator('[data-tiptap-type="block"] .tiptap-text').first()).toHaveValue(
        /Rewritten live by A/,
        { timeout: 5000 }
      )

      // The visible content changes whether or not B has activated an editor.
      await expect(secondUserPage.locator('[data-tiptap-type="block"] .tiptap-target [contenteditable]').first()).toContainText(
        'Rewritten live by A',
        { timeout: 5000 }
      )
      await expect(secondUserPage.locator('[data-tiptap-type="block"] .tiptap-editor-shell')).toHaveCount(activateReceiver ? 1 : 0)
      await secondUserPage.getByTestId('submit').click()
      await expect(secondUserPage).toHaveURL(/\/admin\/pages$/)
      await secondUserPage.goto(entryUrl)
      await expect(secondUserPage.locator('[data-tiptap-type="block"] .tiptap-text').first()).toHaveValue(/Rewritten live by A/)
      await secondUserPage.locator('[data-tiptap-type="block"] .tiptap-activate').first().click()
      await expect(secondUserPage.locator('[data-tiptap-type="block"] [contenteditable=true]').first()).toHaveText('Rewritten live by A')
    })
  }

  // LiveView draws in a copy of what waits for an answer, and the page gets it after that
  for (const [waits, typedIn, apart] of [['the block', 'Role', 0], ['the field itself', 'Name', 1]]) {
    test(`what came while ${waits} waited for an answer shows when its editor leaves`, async ({ page: ann, secondUserPage: bo }) => {
      const socket = await replies(ann)
      const cell = (page, name) => page.locator('.table-rows .table-row').getByRole('textbox', { name })
      const response = await ann.request.post('/e2e/drafts/long-page', { data: { count: 1, modules: ['Person List'] } })
      const url = `/admin/pages/update/${(await response.json()).id}`
      await ann.goto(url)
      await syncLV(ann)
      await ann.getByTestId('add-table-row').click()
      await cell(ann, 'Name').fill('one')
      await syncLV(ann)
      const written = entrySaved(ann)
      await ann.keyboard.press('ControlOrMeta+s')
      await written
      for (const page of [ann, bo]) {
        await page.goto(url)
        await syncLV(page)
      }

      const isBos = message => message.includes('one by Bo')
      const came = socket.received(isBos)
      socket.hold()
      await cell(bo, 'Name').fill('one by Bo')
      await cell(bo, 'Name').blur()
      await came
      const sent = socket.sent(message => message.includes('validate_block'))
      await cell(ann, typedIn).click()
      await ann.keyboard.press(caretTo.lineEnd)
      await ann.keyboard.type(' by Ann')
      await cell(ann, 'Name').click()
      await sent
      socket.releaseThrough(isBos)
      await expect(ann.locator('form[phx-change=validate_block][data-phx-ref-lock]')).toHaveCount(1)
      socket.release()
      await syncLV(ann)
      await ann.getByLabel('URI', { exact: true }).click()
      for (const page of [ann, bo]) await expect(cell(page, 'Name')).toHaveValue('one by Bo')
      // What she typed over his is kept apart
      await expect(ann.getByTestId('typed-over')).toHaveCount(apart)
    })
  }

  test('field presence appears for late joiners, survives remote applies, clears on blur', async ({
    page,
    secondUserPage,
  }) => {
    const entryUrl = await createEntryWithTwoHeaders(page, 'Multiuser Lock Test', 'multiuser-lock-test')

    await page.goto(entryUrl)
    await syncLV(page)

    // A focuses block 1's heading and stays in it
    const ta = page.locator('.header-block textarea').nth(0)
    await ta.click()

    // B joins late — A's focus replays when B joins, so the field must show
    // A's presence WITHOUT waiting for A's next focus event. Nothing is
    // locked: B can still work in the block.
    await secondUserPage.goto(entryUrl)
    await syncLV(secondUserPage)
    const bBlockOne = secondUserPage.locator('.entry-block').nth(0).locator('.block').first()
    const bHeading = bBlockOne.locator('.ref_block').first()
    await expect(bHeading).toHaveAttribute('data-field-presence-user', /\d+/, { timeout: 5000 })
    await expect(bBlockOne.locator('.block-toolbar > .block-presence').first()).toHaveAttribute('data-presence-label', /.+/)
    await expect(bBlockOne).not.toHaveClass(/block-locked/)

    // A edits, then clicks elsewhere INSIDE the same block — B's block
    // re-renders with the edit. The patch resets attributes to server truth;
    // the presence must be re-asserted, not flicker away.
    await ta.fill('Alpha locked edit')
    await awaitBlockDebounce(page)
    await page.locator('.entry-block').nth(0).locator('.block-description').first().click()
    await awaitBlockShip(page)

    await expect(secondUserPage.locator('.header-block textarea').nth(0)).toHaveValue(
      'Alpha locked edit',
      { timeout: 5000 }
    )
    await expect(bBlockOne).toHaveAttribute('data-block-presence-user', /\d+/)

    // A leaves the block entirely → the presence must clear on B
    await page.getByLabel('Title', { exact: true }).click()
    await expect(bBlockOne.locator('[data-field-presence-user]')).toHaveCount(0, { timeout: 5000 })
    await expect(bBlockOne).not.toHaveAttribute('data-block-presence-user', /.*/)
  })

  test('field locks appear for late joiners and survive form patches', async ({
    page,
    secondUserPage,
  }) => {
    const entryUrl = await createEntryWithTwoHeaders(page, 'Multiuser Field Lock', 'multiuser-field-lock')

    await page.goto(entryUrl)
    await syncLV(page)

    // A focuses the Title entry field and stays there
    await page.getByLabel('Title', { exact: true }).click()

    // B joins late — A's active field replays via the join sync request
    await secondUserPage.goto(entryUrl)
    await syncLV(secondUserPage)
    const lockedWrapper = secondUserPage.locator('.field-wrapper.field-locked')
    await expect(lockedWrapper).toHaveCount(1, { timeout: 5000 })
    await expect(lockedWrapper.getByLabel('Title', { exact: true })).toBeAttached()

    // B edits another field — every keystroke re-renders B's form; the
    // sticky lock class must survive the patches (a plain classList.add
    // would be wiped here)
    const uri = secondUserPage.getByLabel('URI')
    await uri.click()
    await uri.fill('multiuser-field-lock-x')
    await awaitBlockDebounce(secondUserPage)

    await expect(secondUserPage.locator('.field-wrapper.field-locked')).toHaveCount(1)
    await expect(lockedWrapper.getByLabel('Title', { exact: true })).toBeAttached()
  })

  // Each editor ships the entry fields it changed, a title set back to the
  // saved one included, and leaving a field releases it. The blurs come
  // straight after the typing, inside the input's debounce: the blur must
  // not overtake the last keystrokes.
  test('entry field edits and reverts reach the other editor, and leaving a field releases it', async ({
    page,
    secondUserPage,
  }) => {
    const entryUrl = await createEntryWithTwoHeaders(page, 'Multiuser Fields', 'multiuser-fields')

    await page.goto(entryUrl)
    await syncLV(page)
    await secondUserPage.goto(entryUrl)
    await syncLV(secondUserPage)

    const aTitle = page.getByLabel('Title', { exact: true })
    const bTitle = secondUserPage.getByLabel('Title', { exact: true })
    const aUri = page.getByLabel('URI')
    const bUri = secondUserPage.getByLabel('URI')
    const bLocks = secondUserPage.locator('.field-wrapper.field-locked')
    const aLocks = page.locator('.field-wrapper.field-locked')

    // A edits the title and leaves it
    await aTitle.click()
    await expect(bLocks).toHaveCount(1, { timeout: 5000 })
    await aTitle.fill('Multiuser Fields, A')
    await aTitle.blur()
    await expect(bTitle).toHaveValue('Multiuser Fields, A', { timeout: 5000 })
    await expect(bLocks).toHaveCount(0, { timeout: 5000 })

    // B sets it back to the saved title and leaves it
    await bTitle.click()
    await expect(aLocks).toHaveCount(1, { timeout: 5000 })
    await bTitle.fill('Multiuser Fields')
    await bTitle.blur()
    await expect(aTitle).toHaveValue('Multiuser Fields', { timeout: 5000 })
    await expect(aLocks).toHaveCount(0, { timeout: 5000 })

    // A edits the URI: B's title stays
    await aUri.click()
    await aUri.fill('multiuser-fields-a')
    await aUri.blur()
    await expect(bUri).toHaveValue('multiuser-fields-a', { timeout: 5000 })
    await syncLV(page)
    await syncLV(secondUserPage)

    for (const p of [page, secondUserPage]) {
      await expect(p.getByLabel('Title', { exact: true })).toHaveValue('Multiuser Fields')
      await expect(p.getByLabel('URI')).toHaveValue('multiuser-fields-a')
      await expect(p.locator('.field-wrapper.field-locked')).toHaveCount(0)
    }

    // A field B is in is released when B leaves the entry
    await bTitle.click()
    await expect(aLocks).toHaveCount(1, { timeout: 5000 })
    await secondUserPage.goto('/admin')
    await expect(aLocks).toHaveCount(0, { timeout: 10000 })

    // Locks are per tab. A's second tab doesn't edit (one tab per user),
    // so it locks nothing, and closing it leaves the field A's first tab is in.
    await secondUserPage.goto(entryUrl)
    await syncLV(secondUserPage)
    const aSecondTab = await page.context().newPage()
    await aSecondTab.goto(entryUrl)
    await syncLV(aSecondTab)
    await expect(aSecondTab.getByTestId('tab-notice')).toBeVisible()

    await aTitle.click()
    await expect(bLocks).toHaveCount(1, { timeout: 5000 })

    await aSecondTab.close()
    await syncLV(secondUserPage)
    await expect(bLocks).toHaveCount(1)
    await expect(bLocks.getByLabel('Title', { exact: true })).toBeAttached()
  })
})
