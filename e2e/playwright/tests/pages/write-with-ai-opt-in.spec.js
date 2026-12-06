import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// Write with AI is opt-in: every request is a paid call. A rich text input
// asks for it with `write_with_ai:` (the project's introduction does, its
// summary does not). A module's switch for its text blocks is in
// field_actions_live_test.exs, and its toolbar button in ai-suggestions.spec.js.
// A fake model answers (E2eProject.FieldActionModel).

test.beforeEach(async ({ page }) => {
  expect((await page.request.post('/e2e/field-ai/on')).ok()).toBe(true)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
})

// AI is application config, and the module cache outlives the sandbox
test.afterEach(async ({ page }) => {
  expect((await page.request.post('/e2e/field-ai/off')).ok()).toBe(true)
})

const writeWithAI = { name: 'Skriv med KI', exact: true }

test('rich text offers Write with AI only where the input asks for it', async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  await page.goto('/admin/projects/projects/update/1')
  await syncLV(page)

  const introduction = page.locator('[data-tiptap-field="introduction"]')
  const summary = page.locator('[data-tiptap-field="summary"]')

  await introduction.locator('.tiptap-target').click()
  await expect(introduction).toHaveAttribute('data-tiptap-ai', 'true')
  await expect(introduction.getByRole('button', writeWithAI)).toBeVisible()

  await summary.scrollIntoViewIfNeeded()
  await summary.locator('.tiptap-target').click()
  await expect(summary.locator('.ProseMirror')).toBeVisible()
  await expect(summary).toHaveAttribute('data-tiptap-ai', 'false')
  await expect(summary.getByRole('button', writeWithAI)).toHaveCount(0)
})
