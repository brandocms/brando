import { test, expect } from '../../test-support/setupAuth'
import { caretTo, syncLV, entrySaved, workStored, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// Two editors in one text of a block, each with the cursor in it. One who hasn't typed in it
// sees what the other writes there. One who has goes on with their own text until they leave
// it: what they type over the other's is kept apart and offered, and the other's stays.

const notice = page => page.getByTestId('typed-over')
const title = page => page.getByLabel('Title', { exact: true })

const texts = {
  'a heading': {
    modules: [],
    text: async page => page.locator('.header-block textarea').first(),
  },
  'rich text': {
    modules: ['Rich Text Article'],
    text: async page => {
      const text = page.locator('.entry-block').nth(1).locator('[data-tiptap-type="block"]')
      await text.locator('.tiptap-activate').click()
      return text.locator('.ProseMirror')
    },
    shows: (text, value) => expect(text).toHaveText(value),
  },
}

const create = async (page, modules) => {
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 1, modules } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return `/admin/pages/update/${(await response.json()).id}`
}

const contentOf = async text => (await text.inputValue().catch(() => text.textContent())) ?? ''

for (const [name, { modules, text, shows = (text, value) => expect(text).toHaveValue(value) }] of Object.entries(texts)) {
  test(`${name} a colleague has changed meanwhile isn't typed over`, async ({ page, secondUserPage: peer }) => {
    test.setTimeout(90000)
    const url = await create(page, modules)
    const heard = []
    for (const on of [page, peer]) {
      await on.clock.install()
      on.on('websocket', socket => socket.on('framereceived', ({ payload }) => heard.push([on, String(payload)])))
    }
    const hears = (on, text) => expect.poll(() => heard.some(([by, said]) => by === on && said.includes(text))).toBe(true)
    for (const on of [page, peer]) {
      await on.goto(url)
      await syncLV(on)
    }
    const [mine, theirs] = [await text(page), await text(peer)]
    for (const its of [mine, theirs]) {
      await its.click()
      await its.press(caretTo.end)
    }
    let before = await contentOf(mine)

    // I see it, as I haven't typed in there, and my cursor stays
    await peer.keyboard.type(' First.')
    before += ' First.'
    await shows(mine, before)

    // They don't, as they have
    await mine.press(caretTo.end)
    await page.keyboard.type(' Mine.')
    await hears(peer, 'Mine.')
    await syncLV(peer)
    await peer.keyboard.type(' Theirs.')
    await expect(notice(peer)).toContainText('changed this text while you were writing in it')
    await shows(theirs, `${before} Theirs.`)
    await expect(notice(page)).toHaveCount(0)

    // All that they type on goes the same way, and they see mine as they leave
    await peer.keyboard.type(' More.')
    await title(peer).focus()
    await shows(theirs, `${before} Mine.`)

    const saved = entrySaved(peer)
    await peer.keyboard.press('ControlOrMeta+s')
    await saved
    await shows(mine, `${before} Mine.`)
    await expect(notice(peer)).toHaveCount(1)

    await notice(peer).getByRole('button', { name: 'Use mine' }).click()
    await shows(theirs, `${before} Theirs. More.`)

    // And the other way round: I'm still in it. What I typed last is long ago
    await hears(page, 'Theirs. More.')
    await syncLV(page)
    await page.clock.fastForward(5000)
    await page.keyboard.type(' On.')
    await expect(notice(page)).toContainText('changed this text while you were writing in it')
    await title(page).focus()
    await shows(mine, `${before} Theirs. More.`)
    await shows(theirs, `${before} Theirs. More.`)
  })

  // LiveView draws a page that is back with what was saved, before what its editor has typed
  test(`${name} with unsaved typing comes back from a lost connection with its cursor`, async ({ page }) => {
    await routeLiveSocket(page)
    await page.goto(await create(page, modules))
    await syncLV(page)
    const mine = await text(page)
    await mine.click()
    await mine.press(caretTo.end)
    const before = await contentOf(mine)
    await page.keyboard.type(' type')
    await workStored(page)
    await page.keyboard.press('ArrowLeft')

    await dropConnection(page)
    const back = page.evaluate(() => new Promise(resolve => {
      window.addEventListener('phx:b:recovery', ({ detail }) => { if (detail.stored) resolve() })
    }))
    await restoreConnection(page)
    await back
    await syncLV(page)
    await page.keyboard.type('X')
    await shows(mine, `${before} typXe`)
  })
}
