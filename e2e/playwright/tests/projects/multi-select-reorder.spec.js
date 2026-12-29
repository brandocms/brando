import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { syncLV } from '../../utils'

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

test.describe('Multi-select reordering', () => {
  let project

  test.beforeEach(async ({ page }) => {
    // The categories are only options to pick; the test is about the
    // project form's multi-select. "Reset value" on it is in
    // multi_select_relation_reset_test.exs.
    const client = await factory(page, 'E2eProject.Projects.Client', {
      name: 'Test Client',
      slug: 'test-client',
      status: 'published',
      language: 'en',
    })
    for (const title of ['Category A', 'Category B', 'Category C']) {
      await factory(page, 'E2eProject.Projects.Category', {
        title,
        slug: title.toLowerCase().replace(' ', '-'),
        status: 'published',
        language: 'en',
      })
    }

    project = await factory(page, 'E2eProject.Projects.Project', {
      title: 'Reorder Test Project',
      slug: 'reorder-test-project',
      client_id: client.id,
      introduction: '<p>Test introduction</p>',
      status: 'published',
      language: 'en',
    })
  })

  test('a new order of the selected items stays, reaches another editor and is saved', async ({ page, secondUserPage }) => {
    await page.goto(`/admin/projects/projects/update/${project.id}`)
    await syncLV(page)

    // Open multi-select modal
    await page
      .locator('#project_project_categories-field-base')
      .getByRole('button', { name: 'Select' })
      .click()
    await syncLV(page)

    // Select categories in order: A, B, C
    await page.getByRole('checkbox', { name: 'Category A' }).click()
    await syncLV(page)
    await page.getByRole('checkbox', { name: 'Category B' }).click()
    await syncLV(page)
    await page.getByRole('checkbox', { name: 'Category C' }).click()
    await syncLV(page)

    // Close modal
    await page.getByRole('button', { name: 'OK' }).click()
    await syncLV(page)

    // Verify the sortable container exists with the hook
    const sortableContainer = page.locator(
      '#project_project_categories-selected-options[data-sequenced]'
    )
    await expect(sortableContainer).toBeVisible()

    // Verify initial order in selected labels
    const selectedLabels = sortableContainer.locator('.selected-label')
    await expect(selectedLabels).toHaveCount(3)
    await expect(selectedLabels.nth(0)).toContainText('Category A')
    await expect(selectedLabels.nth(1)).toContainText('Category B')
    await expect(selectedLabels.nth(2)).toContainText('Category C')

    await secondUserPage.goto(`/admin/projects/projects/update/${project.id}`)
    await syncLV(secondUserPage)
    const theirs = secondUserPage.locator('#project_project_categories-selected-options .selected-label')
    await expect(theirs).toContainText(['Category A', 'Category B', 'Category C'])

    // Drag Category C to first position (before Category A). hover() scrolls
    // the label into view and waits for it to stop moving.
    const categoryC = selectedLabels.filter({ hasText: 'Category C' })
    const categoryA = selectedLabels.filter({ hasText: 'Category A' })
    await categoryC.hover()
    const sourceBox = await categoryC.boundingBox()
    const targetBox = await categoryA.boundingBox()
    await page.mouse.down()
    try {
      await page.mouse.move(sourceBox.x + sourceBox.width / 2 + 10, sourceBox.y + sourceBox.height / 2, { steps: 4 })
      await page.mouse.move(targetBox.x + targetBox.width / 2, targetBox.y + targetBox.height / 2, { steps: 10 })
      // Sortable samples the pointer on a timer. Wait until its placeholder
      // reaches the first slot before dropping the label.
      await expect(selectedLabels.first()).toHaveClass(/\bis-sorting\b/)
    } finally {
      await page.mouse.up()
    }
    await syncLV(page)
    await expect(theirs).toContainText(['Category C', 'Category A', 'Category B'])

    // Another change draws the form again
    await page.getByLabel('Title', { exact: true }).fill('Reorder Test Project, retitled')
    await syncLV(page)

    // Verify new order after drag: C, A, B
    const reorderedLabels = page.locator(
      '#project_project_categories-selected-options .selected-label'
    )
    await expect(reorderedLabels.nth(0)).toContainText('Category C')
    await expect(reorderedLabels.nth(1)).toContainText('Category A')
    await expect(reorderedLabels.nth(2)).toContainText('Category B')

    // Save the project
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/projects\/projects(\?|$)/)
    await syncLV(page)

    // Re-open the project to verify order persisted
    await page.getByRole('link', { name: 'Reorder Test Project, retitled' }).click()
    await syncLV(page)

    // Verify order persisted: C, A, B
    const persistedLabels = page.locator(
      '#project_project_categories-selected-options .selected-label'
    )
    await expect(persistedLabels).toHaveCount(3)
    await expect(persistedLabels.nth(0)).toContainText('Category C')
    await expect(persistedLabels.nth(1)).toContainText('Category A')
    await expect(persistedLabels.nth(2)).toContainText('Category B')
  })

  // The row shows a click at once, and says by that what the next one means:
  // the answer to the first one comes before the form has drawn its pick.
  test('an option clicked again before its pick is drawn is not picked', async ({ page }) => {
    const socket = await replies(page)
    await page.goto(`/admin/projects/projects/update/${project.id}`)
    await syncLV(page)
    await page.locator('#project_project_categories-field-base').getByRole('button', { name: 'Select' }).click()
    await syncLV(page)
    const option = name => page.getByRole('checkbox', { name })

    socket.hold()
    const reply = socket.replyTo('select_option')
    const answered = socket.received(reply)
    await option('Category B').click()
    await answered
    socket.releaseThrough(reply)
    await expect(option('Category B')).toHaveClass(/\boption-selected\b/)
    await expect(option('Category B')).not.toHaveClass(/phx-click-loading/)
    await expect(option('Category B')).not.toBeChecked()
    await option('Category B').click()
    await expect(option('Category B')).not.toHaveClass(/\boption-selected\b/)
    await option('Category C').click()
    socket.release()

    const selected = page.locator('#project_project_categories-selected-options .selected-label')
    await expect(selected).toContainText(['Category C'])
    await expect(option('Category B')).not.toBeChecked()
    await page.getByRole('button', { name: 'OK' }).click()
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/projects\/projects(\?|$)/)
    await page.goto(`/admin/projects/projects/update/${project.id}`)
    await syncLV(page)
    await expect(selected).toHaveCount(1)
    await expect(selected).toContainText(['Category C'])
  })
})
