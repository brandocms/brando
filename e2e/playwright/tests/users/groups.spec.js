import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

test.skip(process.env.BRANDO_AUTHORIZATION_MODE !== 'groups', 'Requires explicit group mode')

// A new group's draft, filtered: a grant the filter hides is kept, the
// navigation warning keeps the draft, and the keyboard opens the review.
// Driven in Norwegian, so the locators name the translated labels.
test('keeps filtered grants and unsaved changes through navigation and keyboard review, in Norwegian', async ({ page }, testInfo) => {
  const response = await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
  expect(response.ok()).toBe(true)

  await page.goto('/admin/groups')
  await syncLV(page)
  await page.setViewportSize({ width: 1440, height: 1000 })
  await expect(page.locator('html')).toHaveAttribute('lang', 'no')
  await expect(page.getByRole('heading', { name: 'Tillatelser', exact: true })).toBeVisible()
  await page.getByRole('button', { name: 'Ny gruppe', exact: true }).click()
  await expect(page.getByLabel('Gruppenavn', { exact: true })).toHaveValue('')
  await page.getByLabel('Gruppenavn', { exact: true }).fill('Norske redaktører')
  await page.getByLabel('Administrasjon: Tilgang', { exact: true }).check()
  await page.getByLabel('Sider: Vis', { exact: true }).check()
  const pagesUpdate = page.locator('input[name="permissions[brando.pages.update]"]')
  await pagesUpdate.check()
  await page.getByLabel('Finn en tillatelse', { exact: true }).fill('Sider')
  await expect(page.getByLabel('Administrasjon: Tilgang', { exact: true })).toHaveCount(0)
  await pagesUpdate.uncheck()
  const review = page.getByRole('button', { name: 'Gjennomgå endringer', exact: true })
  await expect(review).toBeEnabled()

  const cancelled = page.waitForEvent('dialog').then(async dialog => {
    expect(dialog.message()).toBe('Forkaste de ulagrede gruppeendringene dine?')
    await dialog.dismiss()
  })
  await page.getByRole('link', { name: 'Installasjonsgrupper', exact: true }).click()
  await cancelled
  await expect(page).toHaveURL('/admin/groups')
  await expect(page.getByLabel('Gruppenavn', { exact: true })).toHaveValue('Norske redaktører')

  await review.focus()
  await page.keyboard.press('Enter')
  await expect(page.locator('#authorization-review-title')).toBeFocused()
  // The grant the filter hid is added; the one unchecked is not
  await expect(page.locator('.authorization-review')).toContainText('2 tillatelser lagt til')
  await expect(page.locator('.authorization-diff').getByRole('listitem')).toHaveText(['Administrasjon · Tilgang', 'Sider · Vis'])
  await page.screenshot({ path: testInfo.outputPath('norwegian-groups-desktop.png'), fullPage: true })
  await page.setViewportSize({ width: 390, height: 844 })
  // The resize is laid out after the call returns
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  await page.screenshot({ path: testInfo.outputPath('norwegian-groups-mobile.png'), fullPage: true })
  await page.setViewportSize({ width: 1440, height: 1000 })

  await page.getByRole('button', { name: 'Bekreft og lagre', exact: true }).click()
  await expect(page.getByRole('status')).toBeVisible()
  await expect(review).toBeDisabled()
  await page.getByRole('button', { name: /^Medlemmer/ }).click()
  await page.getByRole('button', { name: 'Tillatelser', exact: true }).click()
  await expect(review).toBeDisabled()
})

test('manages a custom group with a reviewed permission change and membership', async ({ page }, testInfo) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  await page.goto('/admin')
  await syncLV(page)
  await page.locator('#navigation [data-nav-expand]').filter({ hasText: 'Configuration' }).click()
  await page.getByRole('link', { name: 'Permissions', exact: true }).click()
  await syncLV(page)
  await expect(page.getByRole('heading', { name: 'Permissions', level: 1, exact: true })).toBeVisible()
  await expect(page.locator('#navigation dd a[href="/admin/groups"]')).toHaveText('Permissions')
  await expect(page.locator('#navigation dt a[href="/admin/groups"]')).toHaveCount(0)
  await page.getByRole('button', { name: 'New group' }).click()
  await expect(page.getByLabel('Group name', { exact: true })).toHaveValue('')
  await page.getByLabel('Group name', { exact: true }).fill('Campaign editors')
  await page.getByLabel('Description', { exact: true }).fill('The team behind our seasonal stories.')
  await page.locator('input[name="permissions[brando.admin.access]"]').check()
  await page.locator('input[name="permissions[brando.pages.read]"]').check()
  await page.locator('input[name="permissions[brando.pages.update]"]').check()
  await page.getByRole('button', { name: 'Review changes', exact: true }).click()
  await expect(page.locator('#authorization-review-title')).toBeFocused()
  await page.screenshot({ path: testInfo.outputPath('authorization-review-desktop.png'), fullPage: true })
  await expect(page.locator('.authorization-review')).toContainText('3 permissions added')
  await page.getByRole('button', { name: 'Confirm & save' }).click()
  await expect(page.getByRole('status')).toContainText('Group saved')

  await page.getByRole('button', { name: /^Members/ }).click()
  await page.getByRole('button', { name: 'Add member', exact: true }).click()
  await page.getByRole('button', { name: 'Add Brando Admin', exact: true }).click()
  await expect(page.locator('.authorization-person')).toContainText('Brando Admin')
  await page.screenshot({ path: testInfo.outputPath('authorization-members-desktop.png'), fullPage: true })
  await page.getByRole('button', { name: 'View access', exact: true }).click()
  await expect(page.locator('.authorization-effective')).toContainText('Protected Superuser access')
  await page.getByRole('button', { name: 'Activity', exact: true }).click()
  await expect(page.locator('.authorization-activity')).toContainText('Membership added')

  await page.getByRole('button', { name: 'Permissions', exact: true }).click()
  await expect(page.getByLabel('Group name', { exact: true })).toHaveValue('Campaign editors')
  await page.screenshot({ path: testInfo.outputPath('authorization-groups-desktop.png'), fullPage: true })
  await page.setViewportSize({ width: 1920, height: 1080 })
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  await page.screenshot({ path: testInfo.outputPath('authorization-groups-wide-desktop.png'), fullPage: true })
  await page.setViewportSize({ width: 768, height: 1024 })
  await expect(page.locator('.authorization-editor')).toBeVisible()
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  await page.screenshot({ path: testInfo.outputPath('authorization-groups-tablet.png'), fullPage: true })
  await page.setViewportSize({ width: 390, height: 844 })
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
  await page.getByLabel('Pages: Edit', { exact: true }).uncheck()
  await page.getByRole('button', { name: 'Review changes', exact: true }).click()
  await expect(page.locator('#authorization-review-title')).toBeFocused()
  await expect(page.locator('.authorization-review')).toContainText('1 permission removed')
  await page.getByRole('button', { name: 'Back to editing' }).click()
  await syncLV(page)
  await expect(page.getByRole('button', { name: 'Review changes', exact: true })).toBeFocused()
  await expect(page.getByLabel('Pages: View', { exact: true })).toBeVisible()
  await page.screenshot({ path: testInfo.outputPath('authorization-groups-mobile.png'), fullPage: true })
})

// Selecting a whole permission row, its mixed state and the search's
// boundaries, what each role's permissions give, and Share preview:
// groups_live_test.exs
