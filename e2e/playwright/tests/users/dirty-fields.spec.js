import { test, expect } from '../../test-support/setupAuth'
import { awaitFieldDebounce, syncLV, setEntryStatus } from '../../utils'

// Two editors on one entry (two browser contexts sharing a sandbox session).
// Only changes that have not reached this form yet are marked on its labels.
test.describe('Unsaved fields of other editors', () => {
  test.use({ actionTimeout: 20000 })
  test.setTimeout(120000)

  const ENTRY = '/admin/pages/update/1'

  const open = async (page) => {
    await page.goto(ENTRY)
    await syncLV(page)
    await expect(page.getByLabel('Title', { exact: true })).toBeVisible()
  }

  const fieldLabel = (page, name) => page.locator(`.brando-form [data-field-presence="${name}"]`)

  const saveAndContinue = async (page) => {
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await syncLV(page)
    await expect(page.locator('.alert.error')).not.toBeVisible()
  }

  test('a focused title reaches this form without a lingering dirty marker', async ({
    page,
    secondUserPage,
  }) => {
    await open(page)
    await open(secondUserPage)

    const aTitle = page.getByLabel('Title', { exact: true })
    const bTitleLabel = fieldLabel(secondUserPage, 'page[title]')

    await aTitle.click()
    await aTitle.fill('Unsaved title by A')
    await awaitFieldDebounce(page)

    await expect(secondUserPage.getByLabel('Title', { exact: true })).toHaveValue('Unsaved title by A')
    await expect(aTitle).toBeFocused()
    await expect(bTitleLabel).not.toHaveAttribute('data-dirty-by')
    await expect(fieldLabel(page, 'page[title]')).not.toHaveAttribute('data-dirty-by')

    // B's own edits re-render B's form. The live title survives the patch.
    const bUri = secondUserPage.getByLabel('URI', { exact: true })
    await bUri.click()
    await bUri.fill('uri-by-b')
    await awaitFieldDebounce(secondUserPage)
    await expect(bTitleLabel).not.toHaveAttribute('data-dirty-by')

    await aTitle.blur()
    await syncLV(page)
    await expect(secondUserPage.getByLabel('Title', { exact: true })).toHaveValue('Unsaved title by A')
    await expect(bTitleLabel).not.toHaveAttribute('data-dirty-by')
  })

  test('an unsaved row stays marked through a patch and clears after save', async ({
    page,
    secondUserPage,
  }, testInfo) => {
    const response = await page.request.post('/e2e/synchronized-translation', {
      data: { source_only: 'true', source_language: 'en' },
    })
    expect(response.ok()).toBeTruthy()
    const { source_id } = await response.json()
    for (const editor of [page, secondUserPage]) {
      await editor.goto(`/admin/sync_test/articles/update/${source_id}`)
      await syncLV(editor)
    }
    const item = p => p.locator('input[name="article[items][0][label]"]')
    const label = fieldLabel(secondUserPage, 'article[items]')
    await item(page).fill('Pending row')
    await expect(label).toHaveAttribute('data-dirty-label', /^Unsaved changes by /)
    await expect(label).toHaveAttribute('data-presence-color-index', /^[0-5]$/)
    await expect(fieldLabel(page, 'article[items]')).not.toHaveAttribute('data-dirty-by')
    await expect(item(secondUserPage)).toHaveValue('Mer')

    await secondUserPage.locator('input[name="article[title]"]').fill('Another title')
    await expect(page.locator('input[name="article[title]"]')).toHaveValue('Another title')
    await expect(label).toHaveAttribute('data-dirty-by')
    await label.locator('xpath=ancestor::fieldset[1]').screenshot({
      path: testInfo.outputPath('dirty-field-mark.png'),
    })
    await saveAndContinue(page)
    await expect(item(secondUserPage)).toHaveValue('Pending row')
    await expect(label).not.toHaveAttribute('data-dirty-by')
  })

  test('a status changed without focus and changed back reaches both open and returning forms', async ({
    page,
    secondUserPage,
  }) => {
    await open(page)
    await open(secondUserPage)

    const status = (p, value) => p.locator(`[data-testid="status-options"] input[value="${value}"]`)
    const pickStatus = async (p, value) => {
      await setEntryStatus(p, value)
      await syncLV(p)
    }
    const bStatusLabel = fieldLabel(secondUserPage, 'page[status]')

    // Status radios send no focus/blur events.
    await pickStatus(page, 'pending')
    await expect(status(secondUserPage, 'pending')).toBeChecked()
    await expect(bStatusLabel).not.toHaveAttribute('data-dirty-by')

    // Joining reads the current status from the session.
    await secondUserPage.reload()
    await syncLV(secondUserPage)
    await expect(status(secondUserPage, 'pending')).toBeChecked()
    await expect(bStatusLabel).not.toHaveAttribute('data-dirty-by')

    // Returning to the saved status is itself an edit.
    await pickStatus(page, 'draft')
    await expect(status(secondUserPage, 'draft')).toBeChecked()
    await expect(bStatusLabel).not.toHaveAttribute('data-dirty-by')

    await saveAndContinue(page)
    await expect(bStatusLabel).not.toHaveAttribute('data-dirty-by')
    await expect(status(secondUserPage, 'draft')).toBeChecked()
  })

  test("a peer's edit of a sibling does not overwrite the field I am typing in", async ({
    page,
    secondUserPage,
  }) => {
    await open(page)
    await open(secondUserPage)

    const aTitle = page.getByLabel('Title', { exact: true })
    const aUri = page.getByLabel('URI', { exact: true })
    const bTitle = secondUserPage.getByLabel('Title', { exact: true })
    const bUri = secondUserPage.getByLabel('URI', { exact: true })

    // A edits the title and moves on.
    await aTitle.click()
    await aTitle.fill('Title by A')
    await awaitFieldDebounce(page)
    await aUri.click()
    await syncLV(page)
    await expect(bTitle).toHaveValue('Title by A')

    // B corrects the title and stays in the field.
    await bTitle.click()
    await bTitle.fill('Title by B')
    await awaitFieldDebounce(secondUserPage)

    // A edits the URI and leaves it while B is still in the title.
    await aUri.fill('uri-by-a')
    await awaitFieldDebounce(page)
    await aUri.blur()
    await syncLV(page)
    await expect(bUri).toHaveValue('uri-by-a')

    // B's title survives blur.
    await bTitle.blur()
    await syncLV(secondUserPage)
    await expect(bTitle).toHaveValue('Title by B')
    await expect(aTitle).toHaveValue('Title by B')

    // A saves last and must not put its old title back.
    await saveAndContinue(page)
    await page.reload()
    await syncLV(page)
    await expect(page.getByLabel('Title', { exact: true })).toHaveValue('Title by B')
  })
})
