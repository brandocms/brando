import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A top-level input declared `readonly: true` or `disabled: true` is locked:
// a save ignores what the browser sends for it, so it must not look or act
// editable. Text inputs render `readonly` (still readable and selectable);
// every other control sits in an inert field base. The fixture is the
// `:locked` form of E2eProject.Projects.Project. Every input type of
// InlineRow's `:locked` form rendering locked is in
// e2e/test/unit/locked_inputs_test.exs.

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

// The locked field whose label is `label`, exactly
const lockedField = (page, label) =>
  page.locator('.field-wrapper[data-locked]').filter({
    has: page.locator(':scope > .label-wrapper .control-label > span:first-child', { hasText: new RegExp(`^${label}$`) }),
  })

// Clicks the middle of `locator` with the mouse, past Playwright's checks
// that the element takes events: an inert control doesn't, which is the claim.
async function clickThrough(page, locator) {
  const box = await locator.boundingBox()
  expect(box).not.toBeNull()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)
  await syncLV(page)
}

async function expectLocked(field) {
  await expect(field).toHaveCount(1)
  await expect(field.locator(':scope > .label-wrapper .field-lock [data-icon]')).toBeVisible()
}

// Typing into a read-only input changes nothing
async function expectReadonlyText(page, field, value) {
  await expectLocked(field)
  const input = field.locator('input.text, textarea.text').first()
  await expect(input).toHaveAttribute('readonly', '')
  await expect(input).toHaveValue(value)
  await input.click()
  await page.keyboard.type('changed')
  await expect(input).toHaveValue(value)
  await expect(field.locator(':scope > .field-base')).not.toHaveAttribute('inert')
}

// An inert control hides what it shows from a screen reader: the label
// reads out the value, in a visually hidden part that an editable field hides
async function expectInert(field, value) {
  await expectLocked(field)
  await expect(field.locator(':scope > .field-base')).toHaveAttribute('inert', '')
  const text = field.locator(':scope > .label-wrapper .control-label > .field-value')
  await expect(text).not.toBeEmpty()
  if (value) await expect(text).toContainText(value)
  expect(await text.evaluate(el => getComputedStyle(el).display)).not.toBe('none')
}

test('locked rich text, selects, multi-select, gallery and entries take no edit', async ({ page }) => {
  const client = await factory(page, 'E2eProject.Projects.Client', {
    name: 'Fjord', slug: 'fjord-locked', status: 'published', language: 'en',
  })
  const project = await factory(page, 'E2eProject.Projects.Project', {
    title: 'Locked project', slug: 'locked-project', status: 'published', language: 'en',
    introduction: '<p>The introduction.</p>', full_case: true, client_id: client.id,
  })

  await page.goto(`/admin/projects/projects/locked/${project.id}`)
  await syncLV(page)

  await expectReadonlyText(page, lockedField(page, 'Title'), 'Locked project')

  // Rich text stays text: no toolbar, and the editor doesn't open for typing
  const introduction = lockedField(page, 'Introduction')
  await expectLocked(introduction)
  await expect(introduction.locator('[data-tiptap-readonly="true"]')).toHaveCount(1)
  await expect(introduction.locator('.tiptap-menu')).toBeHidden()
  // A click doesn't open the editor (keys typed now would reach the page's
  // shortcuts, not a field)
  await introduction.locator('.tiptap-wrapper').click()
  await syncLV(page)
  await expect(introduction.locator('[contenteditable="true"]')).toHaveCount(0)
  await expect(introduction.locator('.tiptap-wrapper')).toContainText('The introduction.')

  for (const name of ['Full case', 'Categories', 'Client', 'Project gallery', 'Related entries']) {
    await expectInert(lockedField(page, name))
  }

  await clickThrough(page, lockedField(page, 'Client').getByRole('button').first())
  await expect(page.getByRole('dialog')).toHaveCount(0)

  await clickThrough(page, lockedField(page, 'Related entries').getByRole('button').first())
  await expect(page.getByRole('dialog')).toHaveCount(0)
})
