import { test, expect } from '../../test-support/setupAuth'
import { seededMedia } from '../../test-support/seededMedia'
import { syncLV } from '../../utils'

for (const [type, field, file, button] of [
  ['image', 'listing_image', 'image.jpg', 'Velg bilde'],
  ['video', 'cover_video', 'video.mp4', 'Velg video'],
]) {
  test(`${type} picker drags the organized range independently of the field selection`, async ({ page }) => {
    expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
    const schema = 'E2eProject.Projects.Project'
    const { id } = await seededMedia(page, type, `${type}:${schema}:${field}`, [file, file, file], { schema, id: 3 })
    await page.goto('/admin/projects/projects/update/3')
    await syncLV(page)
    await page.locator(`#project_${field}-media`).getByRole('button', { name: button, exact: true }).click()

    const picker = page.locator(`#${type}-picker`)
    const grid = picker.locator(`[id^="${type}-picker-grid-"]`)
    const rows = grid.locator(`.${type}-picker__${type}[data-id]`)
    const bar = picker.locator(`.${type}-picker-organize-bar`)
    await expect(rows).toHaveCount(3)
    const ids = await rows.evaluateAll(els => els.map(el => Number(el.dataset.id)))
    await rows.first().click({ modifiers: ['Shift'] })
    await expect(grid.locator('.organize-selected')).toHaveCount(1)
    await rows.last().click({ modifiers: ['ControlOrMeta', 'Shift'] })
    await expect(grid.locator('.organize-selected[draggable=true]')).toHaveCount(3)
    await expect(grid.locator('.selected')).toHaveAttribute('data-id', String(id))
    await expect(grid).toHaveClass(new RegExp(`${type}-picker-grid--organizing`))

    // Only images can drag the selection from outside the grid.
    if (type === 'image') await expect(bar.locator('.image-picker-organize-thumbs img')).toHaveCount(3)
    const source = type === 'image' ? bar : rows.first()
    const data = await source.evaluate(el => {
      const dataTransfer = new DataTransfer()
      el.dispatchEvent(new DragEvent('dragstart', { bubbles: true, dataTransfer }))
      return {
        ids: dataTransfer.getData('application/x-brando-selected-ids'),
        count: dataTransfer.getData('text/plain'),
        global: window.__brandoSelectedIdsDrag,
      }
    })
    expect(data).toEqual({ ids: JSON.stringify(ids), count: '3', global: ids })
    const ghost = page.locator(`.${type}-picker-drag-ghost`)
    await expect(ghost).toHaveText('3')
    await expect(grid).toHaveClass(/selection-dragging/)
    await expect(page.locator('body')).toHaveClass(/selection-dragging/)
    await bar.dispatchEvent('dragend')
    if (type === 'video') {
      await expect(ghost).toHaveCount(1)
      await source.dispatchEvent('dragend')
    }
    await expect(ghost).toHaveCount(0)
    await expect(grid).not.toHaveClass(/selection-dragging/)
    await expect(page.locator('body')).not.toHaveClass(/selection-dragging/)
    expect(await page.evaluate(() => window.__brandoSelectedIdsDrag)).toBeNull()

    await bar.getByRole('button', { name: 'Tøm' }).click()
    await expect(grid.locator('.organize-selected, [draggable=true]')).toHaveCount(0)
    await expect(grid.locator('.selected')).toHaveAttribute('data-id', String(id))
  })
}
