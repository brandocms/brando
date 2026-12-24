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
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: /Save and continue editing/ }).click()
  await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean', { timeout: 15000 })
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
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await title(page).focus()
  await expect(page.locator('[data-text-session]')).toHaveCount(0)
  expect(await title(page).evaluate(el => !!el.brandoText)).toBe(false)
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
    await other.goto('/admin')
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
    for (const user of [page, other]) await expect(editor(user)).toContainText('Stay for sunset.')
    await expect(editor(page).locator('.collaboration-carets__caret')).toBeVisible()
    await editor(other).press('ControlOrMeta+Home')
    await editor(other).press('ControlOrMeta+ArrowRight')
    await editor(other).press('ControlOrMeta+Shift+ArrowRight')
    await editor(other).press('ControlOrMeta+b')
    await expect(editor(page).locator('strong')).toBeVisible()
    await pictures(page, editor(page), 'rich', testInfo)
    await editor(page).press('ControlOrMeta+z')
    await expect(editor(other)).not.toContainText('🌿')
    await editor(page).press('ControlOrMeta+Shift+z')
    await expect(editor(other)).toContainText('🌿')
    await save(other)
    await page.goto('/admin')
    await other.goto('/admin')
    await page.goto(url)
    await expect(editor(page)).toHaveText(text)
    await expect(editor(page).locator('strong')).toBeVisible()
  })

  test('an unrelated save preserves unknown rich content', async ({ page }) => {
    const content = '<p class="unknown" data-legacy="original">Visit <strong>Havglimt</strong>.</p>'
    const url = await project(page, content)
    await page.goto(url)
    const input = intro(page).locator('.tiptap-text')
    await expect(input).toHaveValue(content)
    await ready(title(page))
    await title(page).fill('A new title')
    await save(page)
    await page.goto(url)
    await expect(title(page)).toHaveValue('A new title')
    await expect(input).toHaveValue(content)
  })
})
