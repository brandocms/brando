import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A colleague has emptied the title, and one's own save is refused for it: the alert says
// whose doing it is, and the page goes there. The cursor doesn't, as it would lock the field
// for the one who is to mend it.
test('a save refused for what a colleague did goes to the field, and leaves it to them', async ({ page, secondUserPage }) => {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill('Refused')
  await page.getByLabel('URI').fill('refused')
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/update\//, { timeout: 30000 })
  await secondUserPage.goto(page.url())
  await syncLV(secondUserPage)
  // Who came last has the other's name
  await page.reload()
  await syncLV(page)

  const title = on => on.getByLabel('Title', { exact: true })
  await title(secondUserPage).fill('')
  await secondUserPage.getByLabel('URI').focus()
  await expect(title(page)).toHaveValue('')
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight))
  await page.keyboard.press('ControlOrMeta+s')

  const alert = page.locator('dialog.admin-dialog')
  await expect(alert).toContainText('It isn’t saved yet')
  await expect(alert).toContainText(/Title is empty: .+ emptied it\./)
  await alert.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(alert).toBeHidden()
  await expect(title(page)).toBeInViewport()
  await expect(title(page)).not.toBeFocused()
  await title(secondUserPage).fill('Mended by the one who did it')
  await expect(title(page)).toHaveValue('Mended by the one who did it')

  // One's own takes the cursor along
  await title(page).fill('')
  await page.keyboard.press('ControlOrMeta+s')
  await expect(alert).toContainText('Title is empty.')
  await alert.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(title(page)).toBeFocused()
})
