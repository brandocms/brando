import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// The published contact form of E2EFixtureController `site-form`, held by the
// page "Contact" at /contact-us.
test.beforeEach(async ({ page }) => {
  const response = await page.request.post('/e2e/setup_fixtures/site-form')
  expect(response.ok()).toBeTruthy()
})

const openForm = async page => {
  await page.goto('/admin/config/forms')
  await syncLV(page)
  await page.getByRole('link', { name: 'Contact us' }).click()
  await syncLV(page)
}

const tab = (page, name) => page.locator('.form-tab-customs').getByRole('button', { name, exact: true })

const save = async page => {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/config/forms')
}

const send = async page => {
  await page.goto('/contact-us')
  const form = page.locator('form#form-contact')
  await form.getByLabel('Name').fill('Ada Lovelace')
  await form.getByLabel('Email').fill('ada@example.com')
  await form.getByRole('button', { name: 'Send' }).click()
}

test('a form sends visitors on to its page once it is sent', async ({ page }) => {
  await openForm(page)
  await tab(page, 'Messages').click()
  await page.locator('input[name="form[redirect_url]"]').fill('/thank-you')
  await syncLV(page)
  await save(page)

  await send(page)
  await expect(page).toHaveURL(/\/thank-you$/)
})
