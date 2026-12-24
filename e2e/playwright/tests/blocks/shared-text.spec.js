import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

const flag = async (page, action) => {
  const response = await page.request.post('/e2e/collaborative-text/' + action)
  expect(response.ok(), await response.text()).toBeTruthy()
}

const create = async page => {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill('Coastal gardens')
  await page.getByLabel('URI').fill('coastal-gardens')
  await page.getByRole('button', { name: 'Add block' }).last().click()
  await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
  await page.getByRole('button', { name: 'HEEx Parity', exact: true }).click()
  await syncLV(page)
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: /Save and continue editing/ }).click()
  await expect(page).toHaveURL(/\/update\//)
  await expect(page.locator('.entry-block')).toHaveCount(1)
  return new URL(page.url()).pathname
}

const open = async (page, url) => {
  await page.goto(url)
  await syncLV(page)
  await expect(page.locator('.brando-form[data-text-session]')).toBeVisible()
  await expect(page.locator('.entry-block')).toHaveCount(1)
}

const ready = async input => {
  await input.focus()
  await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
}

const title = page => page.getByLabel('Title', { exact: true })
const headline = page => page.locator('.entry-block').getByLabel('Headline', { exact: true })
const header = page => page.locator('.entry-block .header-block textarea')
const save = async page => {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/(pages|projects\/projects)$/)
}

const project = async (page, introduction) => {
  const fixture = async (type, attributes) => {
    const schema = 'E2eProject.Projects.' + type
    const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
    expect(response.ok(), await response.text()).toBeTruthy()
    return response.json()
  }
  const client = await fixture('Client', { name: 'Havglimt', slug: 'havglimt', status: 'published', language: 'en' })
  const entry = await fixture('Project', { title: 'Coastal gardens', slug: 'coastal-gardens', introduction, client_id: client.id, status: 'draft', language: 'en' })
  return '/admin/projects/projects/update/' + entry.id
}

const pictures = async (page, field, name, testInfo) => {
  for (const [width, height] of [[1440, 900], [390, 844]]) {
    await page.setViewportSize({ width, height })
    await field.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }))
    await page.mouse.move(0, 0)
    await page.screenshot({ path: testInfo.outputPath(`${name}-${width}.png`) })
  }
  await page.setViewportSize({ width: 1440, height: 900 })
}

const intro = page => page.locator('[data-footnote-field="introduction"]')
const editor = page => intro(page).locator('.tiptap[contenteditable=true]')
test('disabled forms keep ordinary inputs without a text binding', async ({ page }) => {
  const events = []
  page.on('websocket', ws => ws.on('framesent', ({ payload }) => {
    if (typeof payload === 'string' && payload.includes('shared_text')) events.push(payload)
  }))
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await title(page).focus()
  await expect(page.locator('[data-text-session]')).toHaveCount(0)
  expect(await title(page).evaluate(el => !!el.brandoText)).toBe(false)
  const response = await page.request.post('/e2e/collaborative-text/memory', { data: { id: 1 } })
  expect(await response.json()).toMatchObject({ document: false, snapshots: 0 })
  expect(events).toEqual([])
})

test.describe('Shared text', () => {
  test.setTimeout(90000)
  test.beforeEach(async ({ page }) => flag(page, 'on'))
  test.afterEach(async ({ page }) => flag(page, 'off'))

  test('simultaneous entry edits, undo, block inputs and an immediate save by the peer', async ({ page, secondUserPage: other }, testInfo) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    await Promise.all([ready(title(page)), ready(title(other))])
    await title(page).press('Home')
    await title(other).press('End')
    await Promise.all([page.keyboard.insertText('Our '), other.keyboard.insertText(' 🌱')])
    for (const user of [page, other]) await expect(title(user)).toHaveValue('Our Coastal gardens 🌱')
    await pictures(page, title(page), 'title', testInfo)
    await title(page).press('ControlOrMeta+z')
    await expect(title(other)).toHaveValue('Coastal gardens 🌱')
    await Promise.all([ready(header(page)), ready(header(other))])
    await header(page).fill('An island')
    await expect(header(other)).toHaveValue('An island')
    await header(page).press('Home')
    await header(other).press('End')
    await Promise.all([page.keyboard.insertText('Visit '), other.keyboard.insertText(' garden')])
    for (const user of [page, other]) await expect(header(user)).toHaveValue('Visit An island garden')
    await ready(headline(page))
    await headline(page).fill('Summer by the sea')
    await save(other)
    await page.goto('/admin')
    await open(page, url)
    await expect(title(page)).toHaveValue('Coastal gardens 🌱')
    await expect(header(page)).toHaveValue('Visit An island garden')
    await expect(headline(page)).toHaveValue('Summer by the sea')
  })

  test('rich text and carets follow concurrent edits, marks and undo', async ({ page, secondUserPage: other }, testInfo) => {
    const url = await project(page, '<p>Walk through the gardens and down to the sea.</p>')
    await Promise.all([page.goto(url), other.goto(url)])
    for (const user of [page, other]) {
      await expect(editor(user)).toHaveText('Walk through the gardens and down to the sea.')
      await expect.poll(() => intro(user).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)
    }
    await editor(page).press('ControlOrMeta+Home')
    await editor(other).press('ControlOrMeta+End')
    await Promise.all([page.keyboard.insertText('🌿 '), other.keyboard.insertText(' Stay for sunset.')])
    const text = '🌿 Walk through the gardens and down to the sea. Stay for sunset.'
    for (const user of [page, other]) {
      await expect(editor(user)).toContainText('Stay for sunset.')
      await expect(editor(user)).toContainText('🌿')
    }
    await expect(editor(page).locator('.collaboration-carets__caret')).toBeVisible()
    await editor(other).press('ControlOrMeta+End')
    await other.keyboard.press('ArrowLeft')
    for (let i = 0; i < 6; i++) await other.keyboard.press('Shift+ArrowLeft')
    expect(await other.evaluate(() => getSelection().toString())).toBe('sunset')
    await other.keyboard.press('ControlOrMeta+b')
    await expect(editor(page).locator('strong')).toContainText('sunset')
    await other.keyboard.press('ControlOrMeta+Home')
    await other.keyboard.press('ControlOrMeta+ArrowRight')
    await pictures(page, editor(page), 'rich', testInfo)
    await editor(page).press('ControlOrMeta+z')
    await expect(editor(other)).not.toContainText('🌿')
    await editor(page).press('ControlOrMeta+Shift+z')
    await expect(editor(other)).toContainText('🌿')
    await save(other)
    await page.goto('/admin')
    await page.goto(url)
    await expect(editor(page)).toHaveText(text)
    await expect(editor(page).locator('strong')).toContainText('sunset')
  })

  test('lazy block fragments merge and survive a peer save', async ({ page, secondUserPage: other }) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    const field = user => user.locator('[data-tiptap-type="block"]').first()
    const body = user => field(user).locator('.tiptap[contenteditable=true]')
    for (const user of [page, other]) {
      await field(user).locator('.tiptap-activate').click()
      await expect(body(user)).toContainText('HEEx body')
      await expect.poll(() => field(user).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)
    }
    await body(page).press('ControlOrMeta+Home')
    await body(other).press('ControlOrMeta+End')
    await Promise.all([page.keyboard.insertText('Our '), other.keyboard.insertText(' 🌱')])
    for (const user of [page, other]) await expect(field(user).locator('.tiptap-text')).toHaveValue('<p>Our HEEx body 🌱</p>')
    await save(other)
    await page.goto('/admin')
    await open(page, url)
    await expect(field(page).locator('.tiptap-text')).toHaveValue('<p>Our HEEx body 🌱</p>')
  })

  test('two identically named child inputs keep their own text through a save', async ({ page, secondUserPage: other }) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await title(page).fill('Our team')
    await page.getByLabel('URI').fill('our-team')
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
    await page.getByRole('button', { name: 'Team Section' }).click()
    const row = page.locator('[data-module-multi="true"]')
    const names = user => user.locator('.block-children .block-vars').getByLabel('Name', { exact: true })
    for (const count of [1, 2]) {
      await row.locator('.block-plus').last().click()
      await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
      await page.getByRole('button', { name: /^Team Member/ }).click()
      await expect(names(page)).toHaveCount(count)
    }
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//)
    const url = new URL(page.url()).pathname
    await Promise.all([page.goto(url), other.goto(url)])
    await Promise.all([ready(names(page).first()), ready(names(other).first())])
    await names(page).first().fill('Bente')
    await expect(names(other).first()).toHaveValue('Bente')
    await names(other).first().press('End')
    await other.keyboard.insertText(' Hansen')
    await ready(names(page).last())
    await names(page).last().fill('Jakob')
    await save(other)
    await page.goto('/admin')
    await page.goto(url)
    await expect(names(page).first()).toHaveValue('Bente Hansen')
    await expect(names(page).last()).toHaveValue('Jakob')
  })

  test('subform rows merge by row key and preserve their siblings', async ({ page, secondUserPage: other }) => {
    const attributes = {
      name: 'Garden trust', slug: 'garden-trust', status: 'draft', language: 'en',
      inline_rows: ['Walk', 'Swim'].map((title, sequence) => ({ title, sequence, status: 'published' })),
    }
    const response = await page.request.post('/__e2e/db/factory', { data: {
      schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'], attributes,
    } })
    expect(response.ok(), await response.text()).toBeTruthy()
    const url = '/admin/projects/clients/update/' + (await response.json()).id
    const rows = user => user.locator('input[name^="client[inline_rows]"][name$="[title]"]')
    const visit = async user => {
      await user.goto(url)
      await syncLV(user)
      await user.getByRole('button', { name: 'Inline fields' }).click()
      await expect(rows(user)).toHaveCount(2)
    }
    await Promise.all([visit(page), visit(other)])
    await Promise.all([ready(rows(page).last()), ready(rows(other).last())])
    await rows(page).last().press('Home')
    await rows(other).last().press('End')
    await Promise.all([page.keyboard.insertText('A '), other.keyboard.insertText(' at sea')])
    await expect(rows(other).last()).toHaveValue('A Swim at sea')
    await other.getByTestId('submit').click()
    await expect(other).toHaveURL(/\/admin\/projects\/clients$/)
    await page.goto('/admin')
    await visit(page)
    await expect(rows(page).first()).toHaveValue('Walk')
    await expect(rows(page).last()).toHaveValue('A Swim at sea')
  })

  test('an unrelated save preserves unknown rich content', async ({ page }) => {
    const content = '<p class="unknown" data-legacy="original">Visit <strong>Havglimt</strong>.</p>'
    const url = await project(page, content)
    await page.goto(url)
    const input = intro(page).locator('.tiptap-text')
    await expect(input).toHaveValue(content)
    await expect(intro(page).getByRole('status')).toContainText('read-only')
    await expect(editor(page)).toHaveCount(0)
    await ready(title(page))
    await title(page).fill('A new title')
    await save(page)
    await page.goto(url)
    await expect(title(page)).toHaveValue('A new title')
    await expect(input).toHaveValue(content)
  })
})
