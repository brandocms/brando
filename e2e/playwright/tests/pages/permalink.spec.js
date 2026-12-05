import { test, expect } from '../../test-support/setupAuth'
import { syncLV, setEntryStatus } from '../../utils'

async function createPage(page) {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await setEntryStatus(page, 'published')
  await page.getByLabel('Title', { exact: true }).fill('About our studio')
  await page.getByLabel('URI', { exact: true }).fill('about-our-studio')
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await page.getByRole('link', { name: 'About our studio', exact: true }).click()
  await syncLV(page)
}

async function changeUrl(page, uri, mode = 'listing') {
  await page.getByLabel('URI', { exact: true }).fill(uri)
  await syncLV(page)
  if (mode === 'self') {
    await page.getByTestId('split-dropdown-button').first().click()
    await page.getByRole('button', { name: 'Save and continue editing' }).click()
  } else if (mode === 'new') {
    await page.getByTestId('split-dropdown-button').first().click()
    await page.getByRole('button', { name: 'Save and create new' }).click()
  } else {
    await page.getByTestId('submit').click()
  }
  const dialog = page.getByRole('dialog', { name: 'URL changed' })
  await expect(dialog).toBeVisible()
  await expect(dialog.getByLabel('From', { exact: true })).toHaveValue('/about-our-studio')
  await expect(dialog.getByLabel('To', { exact: true })).toHaveValue(`/${uri}`)
  return dialog
}

// Offering, creating and declining the redirect, and what the site and SEO
// show afterwards, are LiveView tests in permalink_live_test.exs.

test('escape dismisses the prompt and completes Save and create new', async ({ page }) => {
  await createPage(page)
  const dialog = await changeUrl(page, 'our-studio', 'new')
  await expect.poll(() => dialog.evaluate(el => el.contains(document.activeElement))).toBe(true)
  await page.keyboard.press('Escape')
  await expect(dialog).not.toBeVisible()
  await expect(page).toHaveURL(/\/admin\/pages\/create$/)
})
