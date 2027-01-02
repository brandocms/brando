import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { syncLV } from '../../utils'

// An entry with typing in it that the server hasn't stored asks before it's left, whichever
// way out is taken. What is stored, or saved, or goes along, isn't asked about: a question
// that no test here waits for is dismissed, and the page stays where it is.
test.describe('Leaving an entry', () => {
  test.setTimeout(60000)

  const title = page => page.getByLabel('Title', { exact: true })
  const name = page => page.locator('input[name="client[name]"]')
  // The page says that it holds something in the next frame
  const stored = async page => {
    await page.evaluate(() => new Promise(requestAnimationFrame))
    await expect(page.locator('.draft-pending')).toHaveCount(0)
  }
  // Does `leave`, and answers the question that it asks
  const asked = async (page, leave, answer) => {
    const question = page.waitForEvent('dialog')
    const left = leave()
    const dialog = await question
    expect(dialog.message()).toContain('have not reached recovery storage')
    await dialog[answer]()
    await left
  }

  test('a link asks, and Back, which puts the address back for one who stays, and asks nothing once it is stored', async ({ page }) => {
    const line = await replies(page)
    const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 1, modules: ['Heading'] } })
    const url = `/admin/pages/update/${(await response.json()).id}`
    const back = () => page.evaluate(() => history.back())
    await page.goto('/admin/pages')
    await syncLV(page)
    await page.evaluate(url => window.liveSocket.js().navigate(url), url)
    await expect(title(page)).toHaveValue('Long page')
    await syncLV(page)

    line.hold()
    await title(page).fill('Typed')
    await asked(page, () => page.getByRole('link', { name: 'Pages & Sections' }).click(), 'dismiss')
    await asked(page, back, 'dismiss')
    await expect(page).toHaveURL(url)
    await expect(title(page)).toHaveValue('Typed')
    line.release()
    await stored(page)
    await back()
    await expect(page).toHaveURL('/admin/pages')
    await expect(title(page)).toHaveCount(0)
    await page.goForward()
    await expect(page).toHaveURL(url)
    await expect(title(page)).toBeVisible()
    await syncLV(page)

    line.hold()
    await title(page).fill('Left')
    await asked(page, back, 'accept')
    line.release()
    await expect(page).toHaveURL('/admin/pages')
    await expect(title(page)).toHaveCount(0)
    // No page after it asks about what it can't show
    expect(await page.evaluate(() => {
      const leaves = new Event('beforeunload', { cancelable: true })
      window.dispatchEvent(leaves)
      return leaves.defaultPrevented
    })).toBe(false)
  })

  test('a button that leads away asks, and one can stay where the server has let go of the page', async ({ page }) => {
    const line = await replies(page)
    const response = await page.request.post('/e2e/synchronized-translation', { data: {} })
    const url = `/admin/sync_test/articles/update/${(await response.json()).source_id}`
    await page.goto(url)
    await syncLV(page)
    await page.evaluate(() => { window.sameDocument = true })
    const title = page.locator('input[name$="[title]"]').first()

    line.hold()
    await title.fill('Skrevet')
    await asked(page, () => page.evaluate(() => window.liveSocket.js().navigate('/admin')), 'dismiss')
    line.release()
    await stored(page)

    // Typed on while the server opens the other language
    await page.locator('#content-language-trigger').click()
    const english = page.locator('#content-language-options').getByRole('option', { name: /^English/ })
    await expect(english).toBeVisible()
    line.hold()
    await english.click()
    await title.fill('Skrevet videre')
    await asked(page, line.release, 'dismiss')
    await stored(page)
    await expect(page).toHaveURL(url)
    await expect(title).toHaveValue('Skrevet videre')
    expect(await page.evaluate(() => window.sameDocument)).toBe(true)
    await title.fill('Og videre')
    await syncLV(page)
    await stored(page)
  })

  const newClient = async page => {
    const line = await replies(page)
    await page.goto('/admin/projects/clients/create')
    await syncLV(page)
    await name(page).fill('Client')
    await expect(page.locator('input[name="client[slug]"]')).toHaveValue('client')
    await stored(page)
    return line
  }

  test('what is typed during the first save goes along to the entry', async ({ page }) => {
    const line = await newClient(page)
    line.hold()
    await name(page).fill('Client, saved')
    await name(page).press('ControlOrMeta+s')
    await name(page).fill('Client, saved and on')
    line.release()
    await expect(page).toHaveURL(/\/clients\/update\/\d+$/)
    await expect(name(page)).toHaveValue('Client, saved and on')
    await stored(page)
    // It was this editor who changed it
    await expect(page.getByText('Somebody else changed')).toHaveCount(0)
  })

  test('a save that closes asks about nothing but what is typed after it', async ({ page }) => {
    const line = await newClient(page)
    await name(page).press('ControlOrMeta+s')
    await expect(page).toHaveURL(/\/clients\/update\/\d+$/)
    await expect(name(page)).toHaveValue('Client')
    await syncLV(page)
    const url = page.url()

    await name(page).fill('Client, saved')
    await stored(page)
    line.hold()
    await page.getByTestId('submit').click()
    await name(page).fill('Client, saved and on')
    await asked(page, line.release, 'dismiss')
    await stored(page)
    await expect(page).toHaveURL(url)
    await expect(name(page)).toHaveValue('Client, saved and on')

    // Saved as it is typed, and typed on in: it was this editor who changed it
    line.hold()
    await name(page).fill('Client, again')
    await page.getByTestId('submit').click()
    await name(page).fill('Client, again and on')
    await asked(page, line.release, 'dismiss')
    await stored(page)
    await expect(page.getByText('Somebody else changed')).toHaveCount(0)
    await expect(name(page)).toHaveValue('Client, again and on')

    // Saved as it is typed: the server has answered nothing of it
    line.hold()
    await name(page).fill('Client, closed')
    await page.getByTestId('submit').click()
    line.release()
    await expect(page).toHaveURL('/admin/projects/clients')
    await expect(page.getByText('Client, closed')).toBeVisible()
  })
})
