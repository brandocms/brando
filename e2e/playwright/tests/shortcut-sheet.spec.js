import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'

// The keyboard shortcut sheet (`?`, BrandoAdmin.Components.ShortcutSheet) and
// the shortcuts in assets/src/shortcuts. Driven in Norwegian, so the
// locators name the translated labels.

const sheet = page => page.getByRole('dialog', { name: 'Hurtigtaster' })

test.beforeEach(async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.setViewportSize({ width: 1440, height: 900 })
})

test('? opens the sheet, and escape gives the focus back', async ({ page }) => {
  await page.goto('/admin')
  await syncLV(page)

  const search = page.locator('#nav-search')
  await search.focus()
  await page.keyboard.press('?')
  await expect(sheet(page)).toBeVisible()
  await expect(page.locator('#shortcut-sheet-title')).toBeFocused()

  // Grouped, with the "go to" rows this user can follow
  await expect(sheet(page).getByRole('heading', { level: 3 })).toHaveCount(4)
  await expect(sheet(page).locator('[data-shortcut="go-dashboard"] dt')).toHaveText('Gå til Dashbord')
  await expect(sheet(page).locator('[data-shortcut="go-dashboard"] kbd')).toHaveText(['G', 'D'])
  await expect(sheet(page).locator('[data-shortcut="undo"] dt')).toHaveText('Angre skriving, ellers siste blokk som ble flyttet eller slettet')

  await page.keyboard.press('Escape')
  await expect(sheet(page)).toBeHidden()
  await expect(search).toBeFocused()
})

// Without motion, Escape closes the sheet at once but its `close` event comes
// a task later. Reopened in between, the sheet must stay open.
test('the sheet closed and reopened at once, without motion, stays open', async ({ page }) => {
  await page.emulateMedia({ reducedMotion: 'reduce' })
  await page.goto('/admin')
  await syncLV(page)
  await page.keyboard.press('?')
  await expect(sheet(page)).toBeVisible()
  await page.evaluate(() => {
    document.querySelector('#shortcut-sheet').dispatchEvent(new Event('cancel', { cancelable: true }))
    document.querySelector('#shortcut-sheet').dispatchEvent(new CustomEvent('brando:shortcuts:open'))
  })
  await expect(sheet(page)).toBeVisible()
  await expect(page.locator('#shortcut-sheet')).toHaveAttribute('data-dialog-open', 'true')
  await expect(page.locator('#shortcut-sheet-title')).toBeFocused()
})

// Single keys on a listing: typed into its filter they are text, and outside
// it they focus the filter, open a new entry and go to other screens.
test('single keys type in a text field, and outside it focus the filter, create and go to', async ({ page }) => {
  await page.goto('/admin/projects/projects')
  await syncLV(page)

  // ? typed in a text field is text
  const filter = page.locator('.filter input[type="text"]').first()
  await filter.click()
  await filter.press('?')
  await expect(filter).toHaveValue('?')
  await expect(sheet(page)).toBeHidden()

  // and so is a sequence
  await filter.fill('')
  await filter.pressSequentially('gd')
  await expect(filter).toHaveValue('gd')
  await expect(page).toHaveURL(/\/admin\/projects\/projects/)
  await filter.fill('')
  await filter.blur()

  // f focuses the listing's filter, c opens a new entry
  await page.keyboard.press('f')
  await expect(filter).toBeFocused()
  await filter.blur()

  await page.keyboard.press('c')
  await expect(page).toHaveURL(/\/admin\/projects\/projects\/create$/)
  await page.goBack()
  await expect(page).toHaveURL(/\/admin\/projects\/projects$/)
  await syncLV(page)

  // g then d goes to the dashboard, g then s to search
  await page.keyboard.press('g')
  await page.keyboard.press('d')
  await expect(page).toHaveURL(/\/admin$/)
  await syncLV(page)

  await page.keyboard.press('g')
  await page.keyboard.press('s')
  await expect(page).toHaveURL(/\/admin\/search$/)
})

test('the command palette and the user menu open the sheet', async ({ page }) => {
  await page.goto('/admin')
  await syncLV(page)

  await page.keyboard.press('ControlOrMeta+k')
  await expect(page.locator('#command-palette-dialog')).toBeVisible()
  await page.locator('#command-palette-input').fill('hurtig')
  await expect(page.locator('#command-palette-results')).toHaveAttribute('data-query', 'hurtig')
  await page.getByRole('option', { name: 'Hurtigtaster' }).click()
  await expect(page.locator('#command-palette-dialog')).toBeHidden()
  await expect(sheet(page)).toBeVisible()
  await sheet(page).getByRole('button', { name: 'Lukk' }).click()
  await expect(sheet(page)).toBeHidden()

  await page.getByTestId('current-user').click()
  await page.getByRole('button', { name: 'Hurtigtaster' }).click()
  await expect(sheet(page)).toBeVisible()
})

test('turned off, single keys do nothing until turned back on', async ({ page }) => {
  await page.goto('/admin/projects/projects')
  await syncLV(page)

  await page.keyboard.press('?')
  await sheet(page).getByRole('checkbox', { name: 'Hurtigtaster med én tast' }).uncheck()
  await page.keyboard.press('Escape')
  await expect(sheet(page)).toBeHidden()

  await page.keyboard.press('g')
  await page.keyboard.press('d')
  await page.keyboard.press('?')
  await expect(sheet(page)).toBeHidden()
  await expect(page).toHaveURL(/\/admin\/projects\/projects$/)

  // ⌘K is not a single key
  await page.keyboard.press('ControlOrMeta+k')
  await expect(page.locator('#command-palette-dialog')).toBeVisible()
  // `>` lists commands only: the shortcuts row is the first
  await page.locator('#command-palette-input').fill('> hurtig')
  await expect(page.locator('#command-palette-results')).toHaveAttribute('data-query', '> hurtig')
  await page.keyboard.press('Enter')
  await sheet(page).getByRole('checkbox', { name: 'Hurtigtaster med én tast' }).check()
  await page.keyboard.press('Escape')
  await expect(sheet(page)).toBeHidden()

  await page.keyboard.press('g')
  await page.keyboard.press('d')
  await expect(page).toHaveURL(/\/admin$/)
})

test('g then p opens the live preview in the entry editor, and closes it again', async ({ page }) => {
  test.setTimeout(60000)
  await page.goto('/admin/pages/update/1')
  await syncLV(page)

  await page.keyboard.press('g')
  await page.keyboard.press('p')
  await expect(page.locator('.live-preview-wrapper iframe')).toBeVisible({ timeout: 30000 })
  await syncLV(page)

  await page.keyboard.press('g')
  await page.keyboard.press('p')
  await expect(page.locator('.live-preview-wrapper')).toBeHidden()
})

test('the shortcut sheet fades its backdrop and panel on close', async ({ page }) => {
  await page.goto('/admin')
  await syncLV(page)
  await page.emulateMedia({ reducedMotion: 'no-preference' })
  await page.evaluate(() => document.body.removeAttribute('data-env'))
  await page.locator('#nav-search').focus()
  await page.keyboard.press('?')
  const dialog = sheet(page)
  await expect.poll(() => dialog.evaluate(el => Number(getComputedStyle(el, '::backdrop').opacity))).toBe(1)
  const leaving = await dialog.evaluate(el => new Promise(resolve => {
    el.dispatchEvent(new Event('cancel', { cancelable: true }))
    setTimeout(() => resolve({ open: el.open, panel: Number(getComputedStyle(el).opacity), backdrop: Number(getComputedStyle(el, '::backdrop').opacity) }), 90)
  }))
  expect(leaving.open).toBe(true)
  expect(leaving.panel).toBeGreaterThan(0)
  expect(leaving.panel).toBeLessThan(1)
  expect(leaving.backdrop).toBeGreaterThan(0)
  expect(leaving.backdrop).toBeLessThan(1)
  await expect(dialog).toBeHidden()
  await expect(page.locator('#nav-search')).toBeFocused()
})
