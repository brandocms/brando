import { test, expect } from '../../test-support/setupAuth'
import { caretTo, entrySaved, syncLV } from '../../utils'
import { replies } from '../../test-support/latency'

// What one types in a row is stored in that row, and they go on typing in it, whatever a
// colleague does to the rows around it.
test.describe('What is typed in a row stays in it', () => {
  test.setTimeout(120000)
  test.use({ viewport: { width: 1440, height: 1800 } })

  const rows = page => page.locator('.table-rows .table-row')
  const cell = (row, name) => row.getByRole('textbox', { name })
  const shown = page => rows(page).evaluateAll(rows =>
    rows.map(row => [...row.querySelectorAll('input[type=text]')].map(input => input.value)))
  const addRow = async (page, name, role) => {
    const count = await rows(page).count()
    await page.getByTestId('add-table-row').click()
    await expect(rows(page)).toHaveCount(count + 1)
    await cell(rows(page).last(), 'Name').fill(name)
    await cell(rows(page).last(), 'Role').fill(role)
    await syncLV(page)
  }

  // Both have the page with a table of `names`
  const open = async (ann, bo, names) => {
    await ann.goto('/admin/pages/create')
    await syncLV(ann)
    await ann.getByLabel('Title', { exact: true }).fill('Rows')
    await ann.getByLabel('URI').fill('rows')
    await ann.getByRole('button', { name: 'Add block' }).click()
    await ann.getByRole('button', { name: 'TABLES' }).click()
    await ann.getByRole('button', { name: 'Person List' }).click()
    await syncLV(ann)
    for (const name of names) await addRow(ann, name, `${name}'s role`)
    await ann.keyboard.press('ControlOrMeta+s')
    await expect(ann).toHaveURL(/\/update\//, { timeout: 30000 })
    for (const page of [ann, bo]) {
      await page.goto(ann.url())
      await expect(rows(page)).toHaveCount(names.length)
      await syncLV(page)
    }
  }

  // To the top, or for a picture in a grid to the first place
  const dragFirst = async (rows, handle) => {
    const page = rows.page()
    await rows.first().scrollIntoViewIfNeeded()
    await rows.last().scrollIntoViewIfNeeded()
    const [from, to] = [await rows.last().locator(handle).first().boundingBox(), await rows.first().boundingBox()]
    const [x, y] = [from.x + from.width / 2, from.y + from.height / 2]
    await page.mouse.move(x, y)
    await page.mouse.down()
    await page.mouse.move(x, y - 12, { steps: 4 })
    await page.mouse.move(handle === 'img' ? to.x + to.width / 2 : x, to.y + (handle === 'img' ? to.height / 2 : 4), { steps: 20 })
    await expect(rows.first()).toHaveClass(/is-sorting/)
    await page.mouse.up()
  }

  const text = ' goes on for a while and then some more'
  // Ann types at the end of the input, and what Bo does comes in on the way
  const typeThrough = async (ann, input, change, arrived) => {
    await input.click()
    await ann.keyboard.press(caretTo.lineEnd)
    await Promise.all([ann.keyboard.type(text.slice(0, 20), { delay: 40 }), change()])
    await arrived()
    await ann.keyboard.type(text.slice(20), { delay: 40 })
  }

  const names = page => async () => (await shown(page)).map(([name]) => name)
  const stored = async (ann, bo, expected) => {
    for (const page of [ann, bo]) await expect.poll(() => shown(page)).toEqual(expected)
    await syncLV(ann)
    const answered = entrySaved(bo)
    await bo.keyboard.press('ControlOrMeta+s')
    await answered
    await bo.reload()
    await expect.poll(() => shown(bo)).toEqual(expected)
  }

  const shareTyping = async (page, mode) =>
    expect((await page.request.post(`/e2e/collaborative-text/${mode}`)).ok()).toBe(true)

  for (const shared of ['off', 'on']) test.describe(`with shared typing ${shared}`, () => {
    test.beforeEach(({ page }) => shareTyping(page, shared))
    test.afterEach(({ page }) => shareTyping(page, 'off'))

    for (const before of ['', ' soon']) {
      test(`when a new one is dragged past it${before && ', also when it was typed in before'}`, async ({ page: ann, secondUserPage: bo }) => {
        await open(ann, bo, ['one', 'two'])
        const input = cell(rows(ann).nth(1), 'Role')
        if (before) {
          await input.click()
          await ann.keyboard.press(caretTo.lineEnd)
          await ann.keyboard.type(before)
          await syncLV(ann)
        }
        await addRow(bo, 'three', 'new')
        await expect.poll(names(ann)).toEqual(['one', 'two', 'three'])
        await typeThrough(ann, input, () => dragFirst(rows(bo), '.sort-handle'), () => expect.poll(names(ann)).toEqual(['three', 'one', 'two']))
        await stored(ann, bo, [['three', 'new'], ['one', "one's role"], ['two', `two's role${before}${text}`]])
      })
    }

    test('when it is dragged itself', async ({ page: ann, secondUserPage: bo }) => {
      await open(ann, bo, ['one', 'two'])
      await typeThrough(ann, cell(rows(ann).nth(1), 'Role'), () => dragFirst(rows(bo), '.sort-handle'), () => expect.poll(names(ann)).toEqual(['two', 'one']))
      await stored(ann, bo, [['two', `two's role${text}`], ['one', "one's role"]])
    })

    test('when one is put in above it, and taken out', async ({ page: ann, secondUserPage: bo }) => {
      await open(ann, bo, ['one', 'two', 'three'])
      await rows(bo).nth(1).hover()
      const input = cell(rows(ann).nth(1), 'Role')
      await typeThrough(ann, input, () => rows(bo).nth(1).locator('.subform-insert').click(), () => expect(rows(ann)).toHaveCount(4))
      await typeThrough(ann, cell(rows(ann).nth(2), 'Role'), () => rows(bo).first().locator('.subform-delete').click(), () => expect(rows(ann)).toHaveCount(3))
      await stored(ann, bo, [['', ''], ['two', `two's role${text}${text}`], ['three', "three's role"]])
    })
  })

  // What Bo did is on its way to Ann's page, and what she types goes from the place her row
  // had
  test.describe('with shared typing, before the page hears', () => {
    test.beforeEach(({ page }) => shareTyping(page, 'on'))
    test.afterEach(({ page }) => shareTyping(page, 'off'))

    for (const [what, change, left] of [
      ['its row is dragged', bo => dragFirst(rows(bo), '.sort-handle'), ['two', 'one']],
      ['the row before it is taken out', bo => rows(bo).first().locator('.subform-delete').click(), ['two']],
    ]) test(`that ${what}`, async ({ page: ann, secondUserPage: bo }) => {
      const answers = await replies(ann)
      await open(ann, bo, ['one', 'two'])
      const input = cell(rows(ann).nth(1), 'Role')
      await input.click()
      await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
      await ann.keyboard.press(caretTo.lineEnd)
      answers.hold()
      await change(bo)
      await expect.poll(names(bo)).toEqual(left)
      await ann.keyboard.type(text)
      await expect(cell(rows(bo).first(), 'Role')).toHaveValue(`two's role${text}`)

      // She is out of the input as her page is drawn with the change, and not yet with what
      // she typed since
      await ann.getByLabel('Title', { exact: true }).focus()
      await expect.poll(() => {
        answers.releaseThrough(() => true)
        return names(ann)()
      }, { intervals: [20] }).toEqual(left)
      const moved = cell(rows(ann).first(), 'Role')
      await expect(moved).toHaveValue(`two's role${text}`)
      await moved.focus()
      await ann.keyboard.press(caretTo.lineEnd)
      await ann.keyboard.type(' and on')
      answers.release()
      await stored(ann, bo, [['two', `two's role${text} and on`], ['one', "one's role"]].slice(0, left.length))
    })

    // Each change of hers has had its answer, and she has gone on to something else
    const takenOut = async (ann, bo, type, typed) => {
      const answers = await replies(ann)
      await open(ann, bo, ['one', 'two'])
      const input = cell(rows(ann).nth(1), 'Role')
      await input.click()
      await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
      await ann.keyboard.press(caretTo.lineEnd)
      await ann.keyboard.type(text)
      await expect(ann.locator('.draft-pending')).toHaveCount(0)
      answers.hold()
      await rows(bo).nth(1).hover()
      await rows(bo).nth(1).locator('.subform-delete').click()
      await expect(rows(bo)).toHaveCount(1)
      const answered = answers.received(answers.replyTo('shared_text'))
      await type()
      await expect(input).toHaveValue(typed)
      await answered
      await ann.getByLabel('Title', { exact: true }).focus()
      answers.release()
      await expect(rows(ann)).toHaveCount(1)
      await ann.getByRole('button', { name: 'Review recovery copy' }).click()
      await expect(ann.getByTestId('draft-panel')).toContainText(typed)
    }

    test('that its row is taken out, which puts it on offer', async ({ page: ann, secondUserPage: bo }) => {
      await takenOut(ann, bo, () => ann.keyboard.type('!'), `two's role${text}!`)
    })

    test('that its row is taken out, with what an undo has left', async ({ page: ann, secondUserPage: bo }) => {
      await takenOut(ann, bo, () => ann.keyboard.press('ControlOrMeta+z'), "two's role")
      await expect(ann.getByTestId('draft-panel')).not.toContainText(text)
    })
  })

  // The other lists: three things, of which Ann types in the second as Bo drags the last
  // one first
  const inList = async (ann, bo, { rows, input, handle, texts, open }) => {
    for (const page of [ann, bo]) {
      await open?.(page)
      await expect(rows(page)).toHaveCount(3)
    }
    const before = await texts(rows(ann))
    await typeThrough(ann, input(rows(ann).nth(1)), () => dragFirst(rows(bo), handle),
      () => expect.poll(async () => (await texts(rows(ann)))[0]).toEqual(before[2]))
    const expected = [before[2], before[0], before[1] + text]
    for (const page of [ann, bo]) await expect.poll(() => texts(rows(page))).toEqual(expected)
    await syncLV(ann)
    const answered = entrySaved(bo)
    await bo.keyboard.press('ControlOrMeta+s')
    await answered
    await bo.reload()
    await syncLV(bo)
    await open?.(bo)
    await expect.poll(() => texts(rows(bo))).toEqual(expected)
  }
  const values = selector => rows => rows.evaluateAll((rows, selector) => rows.map(row => row.querySelector(selector).value), selector)

  test('in a note to a picked entry', async ({ page: ann, secondUserPage: bo }) => {
    expect((await ann.request.post('/e2e/setup_fixtures/dated-meta-page')).ok()).toBe(true)
    await ann.goto('/admin/pages')
    await syncLV(ann)
    await ann.getByRole('link', { name: 'Dated projects', exact: true }).click()
    await syncLV(ann)
    const rows = page => page.locator('.module-datasource-selected .identifier')
    await ann.getByRole('button', { name: 'Select entries' }).click()
    const offered = ann.locator('[id^="select-entries-"] .identifier[aria-pressed=false]')
    for (const count of [2, 3]) {
      await offered.first().click()
      await expect(rows(ann)).toHaveCount(count)
    }
    await ann.locator('[id^="select-entries-"] .modal-close').click()
    for (const [index, note] of ['one', 'two', 'three'].entries()) {
      await rows(ann).nth(index).getByRole('button', { name: 'Note' }).click()
      await rows(ann).nth(index).getByLabel('Note').fill(note)
      await syncLV(ann)
    }
    const answered = entrySaved(ann)
    await ann.keyboard.press('ControlOrMeta+s')
    await answered
    for (const page of [bo, ann]) {
      await page.goto(ann.url())
      await syncLV(page)
    }
    await inList(ann, bo, { rows, input: row => row.getByLabel('Note'), handle: '.identifier-title', texts: values('input[name$="[note]"]') })
  })

  test('in a caption', async ({ page: ann, secondUserPage: bo }) => {
    await ann.goto('/admin/pages/create')
    await syncLV(ann)
    await ann.getByLabel('Title', { exact: true }).fill('Captions')
    await ann.getByLabel('URI').fill('captions')
    await ann.getByRole('button', { name: 'Add block' }).click()
    await ann.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await ann.getByRole('button', { name: 'Gallery with Controls' }).click()
    await syncLV(ann)
    const rows = page => page.locator('.gallery-block .gallery-object')
    const files = ['./fixtures/image.jpg', './fixtures/image2.jpg', './fixtures/image.jpg']
    await ann.locator('.gallery-block .file-input').setInputFiles(files)
    await expect(rows(ann).locator('.gallery-tile-square img')).toHaveCount(3, { timeout: 30000 })
    await ann.keyboard.press('ControlOrMeta+s')
    await expect(ann).toHaveURL(/\/update\//, { timeout: 30000 })
    for (const page of [bo, ann]) {
      await page.goto(ann.url())
      await syncLV(page)
    }
    for (const [index, alt] of ['one', 'two', 'three'].entries()) {
      await rows(ann).nth(index).getByRole('button', { name: 'Configure' }).click()
      await rows(ann).nth(index).getByRole('textbox', { name: 'Alt text' }).fill(alt)
      await syncLV(ann)
      if (index < 2) await rows(ann).nth(index).getByRole('button', { name: 'Close dialog' }).click()
    }
    await rows(ann).nth(2).getByRole('button', { name: 'Close dialog' }).click()
    await rows(ann).nth(1).getByRole('button', { name: 'Configure' }).click()
    await expect.poll(() => values('input[name$="[alt]"]')(rows(bo))).toEqual(['one', 'two', 'three'])
    await inList(ann, bo, { rows, input: row => row.getByRole('textbox', { name: 'Alt text' }), handle: 'img', texts: values('input[name$="[alt]"]') })
  })

  test('in an option of a variable', async ({ page: ann, secondUserPage: bo }) => {
    const option = value => ({ value, label: { en: value } })
    const response = await ann.request.post('/__e2e/db/factory', {
      data: {
        schema: 'Brando.Pages.Page', creator_id: 1, fields: ['id'],
        attributes: {
          title: 'Options', uri: 'options', language: 'en', status: 'published', template: 'default.html',
          vars: [{
            type: 'select', key: 'layout', label: { en: 'Layout' }, value: 'one', placement: 'content', width: 'full',
            options: ['one', 'two', 'three'].map(option),
          }],
        },
      },
    })
    expect(response.ok(), await response.text()).toBeTruthy()
    const { id } = await response.json()
    for (const page of [ann, bo]) {
      await page.goto(`/admin/pages/update/${id}`)
      await syncLV(page)
    }
    const open = async page => {
      await page.getByRole('button', { name: 'Advanced' }).click()
      await page.locator('.subform-entry .variable-header').click()
    }
    const value = 'input[name$="[value]"]'
    await inList(ann, bo, {
      rows: page => page.locator('.subform-entry .variable-option'), open, input: row => row.locator(value), handle: '.sort-handle', texts: values(value),
    })
  })
})
