// The Publish button under the site switcher, on a static site the
// installation serves itself (`multi-site-static`). Runs only on a server
// started with BRANDO_E2E_MULTI_SITE=1 (playwright.config.js):
//
//   cd e2e && source .envrc
//   BRANDO_E2E_MULTI_SITE=1 scripts/server.sh start
//   cd playwright && BRANDO_E2E_MULTI_SITE=1 BRANDO_E2E_REUSE_SERVER=true \
//     pnpm playwright test tests/multi-site/publish-button.spec.js
import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

test('publishes the changes from the panel, and says published', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/multi-site-static')).ok()).toBe(true)
  await page.goto('/admin')
  await syncLV(page)

  // Nothing is deployed yet: everything is a change
  const button = page.getByTestId('publish-button')
  await expect(button).toHaveAccessibleName(/Not published yet.*Publish/)
  await expect(button).toHaveAttribute('aria-expanded', 'false')

  await button.click()
  const panel = page.getByRole('dialog', { name: 'Publish changes' })
  await expect(panel).toBeVisible()
  await expect(button).toHaveAttribute('aria-expanded', 'true')
  await expect(panel.getByRole('heading', { name: 'What will go out' })).toBeVisible()

  // Builds, then deploys; the E2E server runs the jobs as they are queued
  await panel.getByRole('button', { name: 'Publish', exact: true }).click()
  await expect(panel).toBeHidden()
  await expect(button).toHaveAccessibleName(/Published/)

  await button.click()
  const published = page.getByRole('dialog', { name: 'Published' })
  await expect(published.getByRole('link', { name: 'Open Publishing' })).toBeVisible()
  await published.getByRole('link', { name: 'Open Publishing' }).click()
  await expect(page).toHaveURL(/\/admin\/config\/publishing/)
  await syncLV(page)
  // The build it made is the deployed one
  await expect(page.locator('tbody[id^="ssg-build-"]')).toHaveCount(1)
  await expect(page.locator('tbody[id^="ssg-build-"] .badge-dot')).toHaveCount(1)
  // and Live now says so
  await expect(page.locator('#publishing-live dl')).toBeVisible()
})

test('reviews a first publication and deploys that build without rebuilding', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/multi-site-static')).ok()).toBe(true)
  await page.goto('/admin')
  await syncLV(page)
  await page.getByTestId('publish-button').click()
  const panel = page.getByRole('dialog', { name: 'Publish changes' })
  await panel.getByRole('button', { name: 'Review changes' }).click()
  await expect(page).toHaveURL(/\/admin\/config\/publishing\/review\/\d+/)
  const review = page.locator('#impact-review')
  await expect(review).toContainText('First publication')
  await expect(review.locator('#impact-pages')).toBeVisible()
  await review.getByRole('button', { name: 'Deploy v1' }).click()
  await page.locator('dialog.admin-dialog').getByRole('button', { name: 'Deploy', exact: true }).click()
  await expect(page.locator('tbody[id^="ssg-build-"]')).toHaveCount(1)
  await expect(page.locator('tbody[id^="ssg-build-"] .badge-dot')).toHaveCount(1)
})

test('compares the selected build with this site’s deployed version and traces broken links', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/multi-site-impact')).ok()).toBe(true)
  await page.goto('/admin/config/publishing')
  await syncLV(page)
  const candidate = page.locator('tbody[id^="ssg-build-"]').filter({ hasText: 'v4' })
  await candidate.getByRole('link', { name: 'Review changes' }).click()
  const review = page.locator('#impact-review')
  await expect(review).toContainText('Deployed v3')
  await expect(review.locator('.impact-row')).toHaveCount(3)
  await expect(review.locator('.impact-row')).toHaveText([/Modified/, /\/studio\s*Removed/, /\/work\s*Added/])
  await review.locator('summary').filter({ hasText: 'Broken internal link' }).click()
  await expect(review.getByText('/about', { exact: true })).toBeVisible()
  await review.getByRole('button', { name: /Existing/ }).click()
  await expect(review.locator('summary').filter({ hasText: '/logo.svg' })).toBeVisible()
  await review.locator('.impact-row').first().click()
  await expect(page.locator('#impact-0-text')).toContainText('Studio')
  await expect(page.locator('#impact-0-text')).toContainText('Our work')
  const previews = review.locator('.impact-previews')
  await expect(previews.getByRole('link', { name: /Before.*v3/ })).toHaveAttribute('href', /\/__ssg_preview__\//)
  await expect(previews.getByRole('link', { name: /After.*v4/ })).toHaveAttribute('href', /\/__ssg_preview__\//)
})

test('the joined rows switch environments independently of the publishing panel', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/multi-site-publish-ready')).ok()).toBe(true)
  await page.goto('/admin')
  await syncLV(page)

  const site = page.locator('.nav-site')
  const summary = site.locator('summary')
  const button = site.getByTestId('publish-button')
  await expect(page.locator('.navigation-header__detail')).toHaveText('2 sites')
  await expect(summary).toContainText('Acme')
  await expect(button).toHaveAccessibleName(/Build v4 ready.*Review/)
  const box = await summary.boundingBox()
  const row = await button.boundingBox()
  expect(Math.abs(box.y + box.height - row.y)).toBeLessThan(1)
  expect(row.width).toBeCloseTo(box.width, 0)

  await button.press('Enter')
  await expect(page.getByRole('dialog', { name: 'Build v4 is ready' })).toBeVisible()
  await expect(site.locator('#tenant-switcher-options')).toBeHidden()
  await page.keyboard.press('Escape')
  await summary.press('Enter')
  await expect(site.locator('#tenant-switcher-options')).toBeVisible()
  await expect(button).toHaveAttribute('aria-expanded', 'false')
  await site.locator('button[name=environment_key][value=staging]').click()
  await expect(summary).toContainText('Working')
  await expect(button).toHaveCount(0)
})
