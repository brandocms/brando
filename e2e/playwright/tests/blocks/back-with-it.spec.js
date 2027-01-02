import { test, expect } from '../../test-support/setupAuth'
import { allowConnection, caretTo, entrySaved, syncLV, routeLiveSocket, dropConnection, restoreConnection, workStored } from '../../utils'
import { editorOf, quoteRows } from '../../test-support/richTextRows'

// The server stops while somebody writes, as it does with each deploy: what they had
// written, and what they write until it is back, is what their page goes on showing.
test.describe('A page that is back from a server that stopped', () => {
  test.setTimeout(120000)

  const post = async (page, url, data) => {
    const response = await page.request.post(url, { data })
    expect(response.ok(), await response.text()).toBe(true)
    return response.json()
  }
  const openPage = async (...pages) => {
    const { id } = await post(pages[0], '/e2e/drafts/long-page', { count: 2, modules: ['Rich Text Article', 'HEEx Parity', 'Person List'] })
    return open({ schema: 'Brando.Pages.Page', id, url: `/admin/pages/update/${id}` }, pages)
  }
  const openArticle = async (...pages) => {
    const { id } = await post(pages[0], '/__e2e/db/factory', {
      schema: 'E2eProject.SyncTest.Article', creator_id: 1, fields: ['id'],
      attributes: { title: 'Harbour', slug: 'harbour', language: 'en', status: 'published', quotes: [{ text: '<p>First</p>' }, { text: '<p>Second</p>' }] },
    })
    return open({ schema: 'E2eProject.SyncTest.Article', id, url: `/admin/sync_test/articles/update/${id}` }, pages)
  }
  const openFragment = async (...pages) => {
    const { id } = await post(pages[0], '/__e2e/db/factory', {
      schema: 'Brando.Pages.Fragment', creator_id: 1, fields: ['id'],
      attributes: { title: 'Harbour', parent_key: 'harbour', key: 'map', language: 'en', status: 'published', wrapper: 'The harbour' },
    })
    return open({ schema: 'Brando.Pages.Fragment', id, url: `/admin/pages/fragments/update/${id}` }, pages)
  }
  // `lines` are the pages' connections
  const open = async (entry, pages) => {
    const lines = []
    for (const page of pages) {
      lines.push(await routeLiveSocket(page))
      await page.clock.install()
      await page.goto(entry.url)
      await syncLV(page)
    }
    return { ...entry, lines }
  }

  const headings = page => page.locator('.header-block textarea')
  const fields = {
    'a heading in a block': { open: openPage, of: page => headings(page).first() },
    'a rich text in a block': {
      open: openPage,
      of: page => page.locator('[data-tiptap-type="block"] [contenteditable]').first(),
      enter: async page => {
        await page.locator('[data-tiptap-type="block"] .tiptap-activate').first().click()
        await expect(page.locator('[data-tiptap-type="block"] [contenteditable=true]').first()).toBeFocused()
        // The editor puts the caret where it was clicked in the next frame
        await page.evaluate(() => new Promise(requestAnimationFrame))
      },
    },
    'a variable of a block': { open: openPage, of: page => page.getByLabel('Headline', { exact: true }) },
    'the title': { open: openPage, of: page => page.getByLabel('Title', { exact: true }) },
    'a rich text in a row': { open: openArticle, of: page => editorOf(quoteRows(page).nth(1)) },
    code: {
      open: openFragment,
      of: page => page.locator('.code-editor .cm-content'),
      enter: async page => {
        await page.getByRole('button', { name: 'Advanced', exact: true }).click()
        await page.locator('.code-editor .cm-content').click()
      },
    },
  }
  // On the screen, and for a rich text in the input its editor writes to as well
  const textOf = field => field.evaluate(el => {
    const text = el.value ?? el.innerText.trim()
    const code = el.closest('.code-editor')?.querySelector('textarea').value
    if (code !== undefined && code !== text) return `${text} (in the input: ${code})`
    const input = el.closest('[phx-hook="Brando.TipTap"]')?.querySelector('.tiptap-text')
    const held = input && new DOMParser().parseFromString(input.value, 'text/html').body.textContent.trim()
    return !input || held === text ? text : `${text} (in the input: ${held})`
  })
  const goTo = async (page, { of, enter = page => of(page).click() }) => {
    await enter(page)
    await page.keyboard.press(caretTo.end)
  }
  const write = async (page, field, text) => {
    await goTo(page, field)
    await page.keyboard.type(text)
  }

  const stop = async (entry, ...pages) => {
    for (const page of pages) await dropConnection(page)
    await post(pages[0], '/e2e/drafts/stop-session', { schema: entry.schema, id: entry.id })
  }
  // Within the 30s after which LiveView loads a page anew for a push that had no answer
  const start = async (...pages) => {
    for (const page of pages) await page.clock.runFor(15000)
    for (const page of pages) await restoreConnection(page)
  }

  // `write` does something while the page waits for the message that has `from`
  const whileItWaitsFor = async (from, page, entry, write) => {
    const waits = entry.lines[0].holdFrom(from)
    await page.clock.runFor(15000)
    allowConnection(page)
    await waits
    await write()
    entry.lines[0].release()
  }

  const cases = [...Object.keys(fields).map(name => [name, ' [in the gap]']), ['a rich text in a block', '']]
  for (const [name, gap] of cases) {
    test(`${name} shows all that was written${gap ? '' : ', with nothing in the gap'}`, async ({ page }) => {
      const field = fields[name]
      const entry = await field.open(page)
      const saved = await textOf(field.of(page))
      await write(page, field, ' [before]')
      await workStored(page)
      await stop(entry, page)
      await page.keyboard.type(gap)
      await start(page)
      await workStored(page)
      await expect.poll(() => textOf(field.of(page))).toBe(`${saved} [before]${gap}`)
      await page.keyboard.type(' [after]')
      await workStored(page)
      const all = `${saved} [before]${gap} [after]`
      await expect.poll(() => textOf(field.of(page))).toBe(all)
      const written = entrySaved(page)
      await page.keyboard.press('ControlOrMeta+s')
      await written
      await page.goto(entry.url)
      await syncLV(page)
      await expect.poll(() => textOf(field.of(page))).toBe(all)
    })
  }

  // LiveView leaves the field one is in as it is, and notes what the server has there
  for (const name of ['the title', 'a heading in a block', 'code']) {
    test(`${name} keeps the last letters when what came before them was drawn as the server stopped`, async ({ page }) => {
      const field = fields[name]
      const entry = await field.open(page)
      const saved = await textOf(field.of(page))
      const drawn = entry.lines[0].holdFrom(' [sent]')
      await write(page, field, ' [sent]')
      await drawn
      await page.keyboard.type(' [more]')
      entry.lines[0].release()
      await expect.poll(() => textOf(field.of(page))).toBe(`${saved} [sent] [more]`)
      await stop(entry, page)
      await start(page)
      await workStored(page)
      await page.evaluate(() => document.activeElement.blur())
      await page.evaluate(() => new Promise(requestAnimationFrame))
      expect(await textOf(field.of(page))).toBe(`${saved} [sent] [more]`)
    })
  }

  // Ann hasn't seen what Bo wrote
  test('code that is typed while the page waits is kept beside what a colleague has made of it', async ({ page: ann, secondUserPage: bo }) => {
    const entry = await openFragment(ann, bo)
    const { code } = fields
    await goTo(ann, code)
    await dropConnection(ann)
    await ann.keyboard.type(' [in the gap]')
    await write(bo, code, ' [Bo]')
    await bo.evaluate(() => document.activeElement.blur())
    await workStored(bo)
    await whileItWaitsFor('b:recovery', ann, entry, () => ann.keyboard.type(' [waiting]'))
    await expect(ann.getByTestId('typed-over')).toBeVisible()
    const shows = async text => { for (const page of [ann, bo]) await expect.poll(() => textOf(code.of(page))).toBe(text) }
    await shows('The harbour [Bo]')
    await ann.getByTestId('typed-over').getByRole('button', { name: 'Use mine', exact: true }).click()
    await shows('The harbour [in the gap] [waiting]')
  })

  test('code that is typed while the page waits for the answer stays', async ({ page }) => {
    const entry = await openFragment(page)
    const { code } = fields
    await goTo(page, code)
    await stop(entry, page)
    await page.keyboard.type(' [in the gap]')
    await whileItWaitsFor('b:recovery', page, entry, () => page.keyboard.type(' [waiting]'))
    await workStored(page)
    expect(await textOf(code.of(page))).toBe('The harbour [in the gap] [waiting]')
    await save(page)
    await page.goto(entry.url)
    await syncLV(page)
    await expect.poll(() => textOf(code.of(page))).toBe('The harbour [in the gap] [waiting]')
  })

  const save = async page => {
    const written = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    await written
    await syncLV(page)
  }

  // None of them has the focus when the page is back
  test('every field that was written in and left shows what was written', async ({ page }) => {
    const entry = await openPage(page)
    const cell = page.locator('.table-rows .table-row').getByRole('textbox', { name: 'Name' })
    await page.getByTestId('add-table-row').click()
    await expect(cell).toHaveCount(1)
    await cell.fill('Ann')
    await save(page)
    const list = [fields['a heading in a block'], fields['a rich text in a block'], fields['a variable of a block'], { of: () => cell }, fields['the title']]
    const active = page.locator('.entry-block').nth(1).locator('input[type=checkbox][name$="[active]"]').first()
    const texts = () => Promise.all([...list.map(({ of }) => textOf(of(page))), active.isChecked()])
    const saved = await texts()
    for (const field of list) await write(page, field, ' [before]')
    await workStored(page)
    await stop(entry, page)
    for (const field of list) await write(page, { of: field.of }, ' [in the gap]')
    await active.evaluate(input => input.click())
    await page.getByLabel('URI', { exact: true }).click()
    const all = [...saved.slice(0, -1).map(text => `${text} [before] [in the gap]`), !saved.at(-1)]
    await start(page)
    await workStored(page)
    expect(await texts()).toEqual(all)
    await save(page)
    await page.goto(entry.url)
    await syncLV(page)
    await expect.poll(texts).toEqual(all)
  })

  // What was typed just before the line went has arrived, but the page hasn't heard so
  for (const [name, field] of Object.entries(fields)) {
    test(`${name} shows what a colleague has made of it since`, async ({ page: ann, secondUserPage: bo }) => {
      const entry = await field.open(ann, bo)
      const saved = await textOf(field.of(ann))
      const both = async text => {
        for (const page of [ann, bo]) await expect.poll(() => textOf(field.of(page))).toBe(text)
      }
      await goTo(ann, field)
      await syncLV(ann)
      entry.lines[0].deafen()
      await ann.keyboard.type(' [Ann]')
      await both(`${saved} [Ann]`)
      await dropConnection(ann)
      await expect(bo.locator('.field-locked')).toHaveCount(0)
      await write(bo, field, ' [Bo]')
      // In a field one sees one's own until one leaves it. Whoever comes just after that finds it
      // locked, and it is stored later than that.
      await bo.evaluate(() => document.activeElement.blur())
      await workStored(bo)
      await start(ann)
      await both(`${saved} [Ann] [Bo]`)
      await ann.keyboard.press(caretTo.end)
      await ann.keyboard.type('!')
      await both(`${saved} [Ann] [Bo]!`)
      await save(ann)
      await ann.goto(entry.url)
      await syncLV(ann)
      await both(`${saved} [Ann] [Bo]!`)
    })
  }

  test.describe('a number, a choice, a date and a colour', () => {
    const openRow = async (...pages) => {
      const row = { title: 'Row', sequence: 0, status: 'published', amount: 1, kind: 'exhibition', size: 's', starts_on: '2027-02-01', color: '#112233', featured: false, confirmed: false }
      const { id } = await post(pages[0], '/__e2e/db/factory', {
        schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'],
        attributes: { name: 'Harbour', slug: 'harbour', language: 'en', status: 'published', inline_rows: [row] },
      })
      const entry = await open({ schema: 'E2eProject.Projects.Client', id, url: `/admin/projects/clients/update/${id}` }, pages)
      for (const page of pages) await showRow(page)
      return entry
    }
    const showRow = async page => {
      await page.getByRole('button', { name: 'Inline fields' }).click()
      await syncLV(page)
    }
    const rowOf = page => page.locator('.subform--table .subform-entry')
    // As the form sends them, and the faces of the date and the colour
    const shown = page => rowOf(page).evaluate(row => {
      const input = name => row.querySelector(`[name$="[${name}]"]:not([type=hidden])`) ?? row.querySelector(`[name$="[${name}]"]`)
      const data = new FormData(input('title').form)
      const sent = name => data.getAll(input(name).name).at(-1)
      const values = Object.fromEntries(['amount', 'size', 'starts_on', 'color', 'featured', 'confirmed'].map(name => [name, sent(name)]))
      const [day, month] = input('starts_on')._flatpickr.altInput.value.split('/')
      return { ...values, date: `${day}.${month}`, hex: row.querySelector('.color-hex').textContent.trim() }
    })
    const choose = async (page, { amount, size, day, color, on }) => {
      const row = rowOf(page)
      await row.locator('input[name$="[amount]"]').fill(amount)
      await row.locator(`input[name$="[size]"][value="${size}"]`).evaluate(input => input.click())
      await row.locator('input[name$="[starts_on]"]').evaluate((input, day) => input._flatpickr.setDate(`2027-02-${day}`, true), day)
      for (const name of ['featured', 'confirmed']) {
        await row.locator(`input[type=checkbox][name$="[${name}]"]`).evaluate((input, on) => { if (input.checked !== on) input.click() }, on)
      }
      await row.locator('.circle-and-hex').click()
      await row.locator('.picker_editor input').fill(color)
      await row.locator('.picker_done button').click()
      await expect(row.locator('.color-hex')).toHaveText(color)
    }
    const as = ({ amount, size, day, color, on }) =>
      ({ amount, size, starts_on: `2027-02-${day}`, color, featured: `${on}`, confirmed: `${on}`, date: `${day}.02`, hex: color })
    const anns = { amount: '5', size: 'm', day: '05', color: '#5d6b2f', on: true }

    for (const [when, bos] of [
      ['a colleague has changed since the page sent them', { amount: '7', size: 'l', day: '07', color: '#aa3322', on: false }],
      ['a colleague has set back to what it was since the page sent them', { amount: '1', size: 's', day: '01', color: '#112233', on: false }],
      // A checkbox has two ways to go, and both go the same
      ['a colleague has changed too in the gap', { amount: '7', size: 'l', day: '07', color: '#aa3322', on: true }],
    ]) {
      test(`show what ${when}`, async ({ page: ann, secondUserPage: bo }) => {
        const entry = await openRow(ann, bo)
        const both = async choices => {
          for (const page of [ann, bo]) await expect.poll(() => shown(page)).toEqual(as(choices))
        }
        if (when.includes('sent')) {
          entry.lines[0].deafen()
          await choose(ann, anns)
          await expect.poll(() => shown(bo)).toEqual(as(anns))
          await dropConnection(ann)
          // LiveView leaves its class on the date's input, which it doesn't draw: `syncLV` would
          // wait for that
          await rowOf(ann).locator('.phx-change-loading').evaluateAll(inputs => inputs.forEach(input => input.classList.remove('phx-change-loading')))
          await choose(bo, bos)
        } else {
          await dropConnection(ann)
          await choose(ann, anns)
          await choose(bo, bos)
        }
        await workStored(bo)
        expect(await shown(ann)).toEqual(as(anns))
        await start(ann)
        await both(bos)
        // She goes on in another field, and saves
        await rowOf(ann).locator('input[name$="[title]"]').fill('Row by Ann')
        await save(ann)
        await ann.goto(entry.url)
        await syncLV(ann)
        await showRow(ann)
        await both(bos)
      })
    }

    // The server draws the first choice after the second has gone
    test('show the last of two quick choices, whatever is drawn on the way', async ({ page }) => {
      const { lines: [line] } = await openRow(page)
      const days = { starts_on: day => `2027-02-${day}`, starts_at: day => `2027-02-${day}T10:00:00Z` }
      const row = rowOf(page)
      for (const [name, at] of Object.entries(days)) {
        const input = row.locator(`input[name$="[${name}]"]`)
        const box = row.locator('.datetime-wrapper').filter({ has: page.locator(`input[name$="[${name}]"]`) })
        const pick = day => input.evaluate((input, at) => input._flatpickr.setDate(at, true), at(day))
        const drawn = line.holdFrom(at('05'))
        await pick('05')
        await drawn
        await pick('06')
        await expect.poll(() => line.holds(at('06'))).toBe(true)
        line.release(at('06'))
        await expect(box).toHaveAttribute('data-value', at('05'))
        expect(new Date(await input.inputValue())).toEqual(new Date(at('06')))
        line.release()
        await expect(box).toHaveAttribute('data-value', at('06'))
        await workStored(page)
        expect(new Date(await input.inputValue())).toEqual(new Date(at('06')))
      }
    })
  })

  test("an option's value and label, and the type of its field, show what a colleague has made of them since", async ({ page: ann, secondUserPage: bo }) => {
    const { id } = await post(ann, '/__e2e/db/factory', {
      schema: 'Brando.Forms.Form', creator_id: 1, fields: ['id'],
      attributes: {
        title: 'Options', key: 'options', status: 'published', language: 'en',
        fields: [{ key: 'service', type: 'select', label: 'Service', option_values: ['web', 'app'], option_labels: { web: 'Website', app: 'App' } }],
      },
    })
    const entry = await open({ schema: 'Brando.Forms.Form', id, url: `/admin/config/forms/update/${id}` }, [ann, bo])
    const options = page => page.locator('.form-field-options tbody input')
    const type = page => page.locator('select[name$="[type]"]')
    const both = async (...values) => {
      for (const page of [ann, bo]) {
        await expect.poll(async () => [await type(page).inputValue(), ...await options(page).evaluateAll(inputs => inputs.map(({ value }) => value))]).toEqual(values)
      }
    }
    // The label of one option, and the value of the other
    const change = async (page, kind, label, value) => {
      await options(page).nth(1).fill(label)
      await options(page).nth(2).fill(value)
      await options(page).nth(2).blur()
      await type(page).selectOption(kind)
    }
    for (const page of [ann, bo]) {
      await page.locator('.var-chip', { hasText: 'service' }).click()
      await expect(options(page).first()).toBeVisible()
      await syncLV(page)
    }
    entry.lines[0].deafen()
    await change(ann, 'radio', 'Site by Ann', 'ios')
    await both('radio', 'web', 'Site by Ann', 'ios', 'App')
    await dropConnection(ann)
    await change(bo, 'select', 'Site by Bo', 'android')
    await workStored(bo)
    await start(ann)
    await both('select', 'web', 'Site by Bo', 'android', 'App')
  })

  // The page is back, and the server is slow: first with the answer to what the page sent,
  // then with the text that they share
  for (const [same, of] of [['two texts', 'a heading in a block'], ['one rich text', 'a rich text in a block']]) {
    for (const [waits, from] of [['for the answer', 'b:recovery'], ['for the shared text', '"snapshot"']]) {
      test(`what is typed while the page waits ${waits} is there for both, who write in ${same}`, async ({ page: ann, secondUserPage: bo }) => {
        const flag = async is => expect((await ann.request.post(`/e2e/collaborative-text/${is}`)).ok()).toBe(true)
        await flag('on')
        try {
          const entry = await openPage(ann, bo)
          const [text, other] = [fields['a rich text in a block'], fields[of]]
          // Without the names beside the others' carets
          const shown = (page, field) => field.of(page).evaluate(el => {
            const copy = el.cloneNode(true)
            copy.querySelectorAll?.('.collaboration-carets__caret').forEach(caret => caret.remove())
            return el.value ?? copy.textContent
          })
          await write(ann, text, ' [before]')
          await expect.poll(() => shown(bo, text)).toContain('[before]')
          await goTo(bo, other)
          await stop(entry, ann)
          await ann.keyboard.type(' [in the gap]')
          const waits = entry.lines[0].holdFrom(from)
          await ann.clock.runFor(15000)
          allowConnection(ann)
          await waits
          await ann.keyboard.type(' [waiting]')
          await bo.keyboard.type(' [Bo]')
          await expect.poll(() => shown(bo, other)).toContain('[Bo]')
          entry.lines[0].release()
          await ann.keyboard.type(' [after]')
          const all = async page => {
            for (const typed of text === other ? ['[before]', '[waiting] [after]'] : ['[before] [in the gap] [waiting] [after]']) {
              await expect.poll(() => shown(page, text)).toContain(typed)
            }
            await expect.poll(() => shown(page, other)).toContain('[Bo]')
          }
          for (const page of [ann, bo]) await all(page)
          // What was written in the gap in a text that a colleague is in by then isn't put in
          // there: it is offered
          if (text === other) await expect(ann.getByTestId('draft-notice')).toBeVisible()
          await save(ann)
          await ann.goto(entry.url)
          await syncLV(ann)
          await all(ann)
        } finally {
          await flag('off')
        }
      })
    }
  }

  const sharing = async (page, run) => {
    const flag = async is => expect((await page.request.post(`/e2e/collaborative-text/${is}`)).ok()).toBe(true)
    await flag('on')
    try { await run() } finally { await flag('off') }
  }
  // No block has a part in this save, which would wait for it
  test('a save that is asked for before the shared text is there has what was written by then', async ({ page }) => {
    await sharing(page, async () => {
      const text = fields['a rich text in a row']
      const entry = await openArticle(page)
      await write(page, text, ' [before]')
      await workStored(page)
      await stop(entry, page)
      await whileItWaitsFor('"snapshot"', page, entry, async () => {
        await page.keyboard.type(' [waiting]')
        await page.keyboard.press('ControlOrMeta+Shift+s')
      })
      await expect(page).toHaveURL(/\/admin\/sync_test\/articles$/)
      await page.goto(entry.url)
      await syncLV(page)
      await expect.poll(() => textOf(text.of(page))).toBe('Second [before] [waiting]')
    })
  })

  test('where both have written over the same before the shared text is there, hers is offered', async ({ page: ann, secondUserPage: bo }) => {
    await sharing(ann, async () => {
      const text = fields['a rich text in a block']
      const entry = await openPage(ann, bo)
      await write(ann, text, ' [before]')
      await workStored(ann)
      await goTo(bo, text)
      await stop(entry, ann)
      await ann.keyboard.type(' [in the gap]')
      // She asks for the text after that, and it has his
      await whileItWaitsFor('b:recovery', ann, entry, async () => {
        for (let i = 0; i < 5; i++) await ann.keyboard.press('ArrowLeft')
        await ann.keyboard.type('Ann')
        await bo.keyboard.press('ControlOrMeta+a')
        await bo.keyboard.type('All by Bo')
        await workStored(bo)
      })
      for (const page of [ann, bo]) await expect(text.of(page)).toContainText('All by Bo')
      await expect(ann.getByTestId('draft-notice')).toBeVisible()
      await expect(text.of(ann)).not.toContainText('Ann')
    })
  })

  for (const shared of ['off', 'on']) {
    test(`two who write see all of both, with shared typing ${shared}`, async ({ page: ann, secondUserPage: bo }) => {
      const flag = async is => expect((await ann.request.post(`/e2e/collaborative-text/${is}`)).ok()).toBe(true)
      await flag(shared)
      try {
        const entry = await openPage(ann, bo)
        const [text, heading] = [fields['a rich text in a block'], fields['a heading in a block']]
        // On both pages, and stored
        const shows = async (...both) => {
          for (const page of [ann, bo]) {
            await expect.poll(() => Promise.all([text, heading].map(({ of }) => textOf(of(page))))).toEqual(both)
            await expect(page.locator('.draft-pending')).toHaveCount(0)
          }
        }
        await write(ann, text, ' [Ann before]')
        await write(bo, heading, ' [Bo before]')
        await shows('Article content goes here [Ann before]', 'Heading 1 [Bo before]')
        await stop(entry, ann, bo)
        await ann.keyboard.type(' [Ann in the gap]')
        await bo.keyboard.type(' [Bo in the gap]')
        await start(ann, bo)
        await shows('Article content goes here [Ann before] [Ann in the gap]', 'Heading 1 [Bo before] [Bo in the gap]')
        await ann.keyboard.type('!')
        await bo.keyboard.type('!')
        await shows('Article content goes here [Ann before] [Ann in the gap]!', 'Heading 1 [Bo before] [Bo in the gap]!')
      } finally {
        await flag('off')
      }
    })
  }
})
