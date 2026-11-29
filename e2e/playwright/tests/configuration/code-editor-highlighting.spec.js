import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The code editor colours a template's tokens. With two copies of
// @codemirror/language in the admin bundle, basicSetup's highlighter reads a
// syntax tree the HTML language never fills, and every line is plain text.
test('the code editor highlights a module template', async ({ page }) => {
  await page.goto('/admin/config/content/modules')
  await page.getByRole('link', { name: 'Heading', exact: true }).click()
  await syncLV(page)
  await expect(page.getByRole('tab', { name: /^Template/ })).toHaveAttribute('aria-selected', 'true')

  // The seeded template starts `<article b-tpl="…">`: the tag name is a token
  // of its own, in a colour of its own
  const line = page.locator('#module_code-code .cm-line').first()
  const tagName = line.locator('span', { hasText: /^article$/ })
  await expect(tagName).toBeVisible()

  const colour = (locator) => locator.evaluate((el) => getComputedStyle(el).color)
  expect(await colour(tagName)).not.toBe(await colour(line))
})
