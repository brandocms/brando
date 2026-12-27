import { test, expect } from '../../test-support/setupAuth'
import {
  syncLV,
  toggleLivePreview,
  getPreviewFrame,
  clickPreviewContent,
  waitForPreviewReady,
  setPreviewDevice,
} from '../../utils'

// What a var, a ref, an upload, a delete, the active switch or a duplicate
// sends the preview is in block_preview_renders_test.exs. These are the parts
// the browser decides: recovery, the iframe's size and its patching.
test.describe('Live Preview with Blocks, Vars and Refs', () => {
  // Run serially — each test opens a preview channel + renders templates,
  // and parallel execution under full-suite load causes timeouts
  test.setTimeout(60000)

  test.describe('Basic Live Preview', () => {
    // Opening and closing the preview: every test below opens it, and
    // block-preview-targets.spec.js closes it.

    test('live preview restores after LiveSocket reconnect', async ({ page }) => {
      // Exercise the gap between the iframe HTTP load and its channel join.
      // Fast browsers can hide updates lost while recovery is still running.
      const cdp = await page.context().newCDPSession(page)
      await cdp.send('Emulation.setCPUThrottlingRate', { rate: 4 })

      // Navigate to Pages
      await page.goto('/admin/pages/create')
      await syncLV(page)

      // Fill page basics
      await page.getByLabel('Title', { exact: true }).fill('Reconnect Test Page')
      await page.getByLabel('URI').fill('reconnect-test')

      // Add a simple header block
      await page.getByRole('button', { name: 'Add block' }).click()
      await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
      await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
      await page.getByRole('button', { name: 'Styled Header' }).click()
      await syncLV(page)

      // Enable live preview
      await toggleLivePreview(page)
      await waitForPreviewReady(page)

      // Verify preview is active
      const frame = getPreviewFrame(page)
      await expect(frame.locator('header[b-tpl="styled-header"] h1')).toContainText('Header Text')

      // Disconnect the LiveSocket to simulate a network blip
      await page.evaluate(() => new Promise(resolve => window.liveSocket.disconnect(resolve)))

      // Reconnect the LiveSocket — the reconnect hook restores the preview
      await page.evaluate(() => window.liveSocket.connect())
      await syncLV(page)

      // Wait for the preview to be restored by the reconnect hook
      await waitForPreviewReady(page)

      // Verify the preview iframe is visible after restore
      await expect(page.locator('.live-preview-wrapper iframe')).toBeVisible()

      // Get a fresh frame reference (iframe was recreated)
      const restoredFrame = getPreviewFrame(page)

      // Wait for preview to fully restore with block content after reconnect
      await expect(restoredFrame.locator('header[b-tpl="styled-header"] h1')).toContainText('Header Text', { timeout: 10000 })

      // Make a change and verify the preview still updates
      const headerTextarea = page.locator('.header-block textarea')
      await headerTextarea.fill('After Reconnect')
      await syncLV(page)
      await expect(restoredFrame.locator('header[b-tpl="styled-header"] h1')).toContainText('After Reconnect', { timeout: 10000 })
    })

    // Block patches are not in the cache, so a reloaded preview page is served
    // without them. The channel sees the page is behind and the form renders
    // it again, with a notice in the drawer.
    test('a reloaded preview gets its block edits back, with a notice', async ({ page }) => {
      await page.goto('/admin/pages/create')
      await syncLV(page)
      await page.getByLabel('Title', { exact: true }).fill('Lost Patches Page')
      await page.getByLabel('URI').fill('lost-patches')

      await page.getByRole('button', { name: 'Add block' }).click()
      await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
      await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
      await page.getByRole('button', { name: 'Styled Header' }).click()
      await syncLV(page)

      await toggleLivePreview(page)
      await waitForPreviewReady(page)
      const heading = getPreviewFrame(page).locator('header[b-tpl="styled-header"] h1')
      await expect(heading).toContainText('Header Text')

      await page.locator('.header-block textarea').fill('Patched Header')
      await syncLV(page)
      await expect(heading).toContainText('Patched Header')
      // Hidden, the notice has no box over the preview
      await expect(page.locator('.live-preview-notice')).toBeEmpty()
      expect((await page.locator('.live-preview-notice').boundingBox()).height).toBe(0)

      // The preview is sandboxed: it loads again from the admin page, which
      // sends the viewer's cookies (a reload from inside would not)
      await page.locator('#live-preview-frame').evaluate(iframe => {
        iframe.src = iframe.getAttribute('src')
      })

      await expect(page.locator('.live-preview-notice')).toHaveText('The preview was missing some changes, so it was refreshed.')
      await expect(heading).toContainText('Patched Header')
    })

    test('device size buttons work (desktop/tablet/mobile)', async ({ page }) => {
      await page.goto('/admin/pages/create')
      await syncLV(page)

      await page.getByLabel('Title', { exact: true }).fill('Device Test Page')
      await page.getByLabel('URI').fill('device-test')

      // Add a block
      await page.getByRole('button', { name: 'Add block' }).click()
      await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
      await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
      await page.getByRole('button', { name: 'Styled Header' }).click()
      await syncLV(page)

      // Enable live preview
      await toggleLivePreview(page)
      await waitForPreviewReady(page)

      // Check the selected control and the iframe's actual layout viewport.
      // A sleep after clicking cannot establish that the device switch worked.
      const iframe = page.locator('.live-preview-wrapper iframe')
      for (const [device, width] of [['tablet', 768], ['mobile', 375], ['desktop', 1440]]) {
        await setPreviewDevice(page, device)
        await expect(page.locator(`[data-live-preview-target="${device}"]`)).toHaveAttribute('aria-pressed', 'true')
        await expect(iframe).toHaveAttribute('data-live-preview-device', device)
        await expect.poll(() => getPreviewFrame(page).locator('html').evaluate(el => el.clientWidth)).toBe(width)
      }
    })
  })

  test.describe('Image Var + Live Preview', () => {
    // Delivered to the var, the upload alone sends the preview nothing (a
    // LiveView test sees no render): the render comes by way of the browser,
    // so this one stays here.
    test('uploading image var updates preview iframe', async ({ page }) => {
      await page.goto('/admin/pages/create')
      await syncLV(page)

      await page.getByLabel('Title', { exact: true }).fill('Image Var Preview Test Page')
      await page.getByLabel('URI').fill('image-var-preview-test')

      // Add Image and File Vars module
      await page.getByRole('button', { name: 'Add block' }).click()
      await page.getByRole('button', { name: '07 VAR UPLOAD TEST' }).click()
      await expect(page.locator('.module-picker-namespace.active')).toContainText('07 VAR UPLOAD TEST')
      await page.getByRole('button', { name: 'Image and File Vars' }).click()
      await syncLV(page)

      // Enable live preview
      await toggleLivePreview(page)
      await waitForPreviewReady(page)

      const frame = getPreviewFrame(page)

      // Verify no image in preview yet
      await expect(frame.locator('div[b-tpl="image-file-vars"] img')).not.toBeVisible()

      // Upload through the shared field while live preview remains open.
      const imageField = page.locator('.media-field[data-kind="block_var"][id$="-image-media"]')
      await imageField.locator('input[type="file"]').setInputFiles('./fixtures/image.jpg')

      // Wait for image to process
      await expect(imageField.locator('img')).toBeVisible({ timeout: 20000 })
      await expect(imageField).toHaveAttribute('data-asset-id', /\d+/)
      await syncLV(page)

      // Verify image now appears in preview iframe
      const image = frame.locator('div[b-tpl="image-file-vars"] img')
      await expect(image).toBeVisible()
      await setPreviewDevice(page, 'mobile')
      await clickPreviewContent(image)
      await expect(imageField.locator('.media-action-menu > .media-button')).toBeFocused()

      // A presence lock on the image moves the first available action to
      // the file. A disabled file trigger leaves only the Notes field.
      await imageField.evaluate(el => { el.dataset.presenceLocked = 'true' })
      const fileAction = page.locator('.media-field[id$="-file-media"] .media-action-menu > .media-button')
      await image.click()
      await expect(fileAction).toBeFocused()
      await fileAction.evaluate(el => { el.disabled = true })
      await image.click()
      await expect(page.getByRole('textbox', { name: 'Notes', exact: true })).toBeFocused()
    })
  })

  test.describe('Morph Preservation (skipFromChildren)', () => {
    test('video and iframe elements survive morphdom update when their src is unchanged', async ({ page }) => {
      await page.goto('/admin/pages/create')
      await syncLV(page)

      await page.getByLabel('Title', { exact: true }).fill('Morph Preservation Test Page')
      await page.getByLabel('URI').fill('morph-preservation-test')

      // Add Morph Preservation block
      await page.getByRole('button', { name: 'Add block' }).click()
      await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
      await expect(page.locator('.module-picker-namespace.active')).toContainText('05 LIVE PREVIEW TEST')
      await page.getByRole('button', { name: 'Morph Preservation' }).click()
      await syncLV(page)

      // Enable live preview
      await toggleLivePreview(page)
      await waitForPreviewReady(page)

      const frame = getPreviewFrame(page)
      // The video container exists but may be CSS-hidden (page styles hide unbooted videos)
      await expect(frame.locator('[data-smart-video]')).toHaveCount(1)
      await expect(frame.locator('iframe.embed-frame')).toBeVisible()

      // Stamp a custom property on the iframe to track DOM identity through
      // both updates; the video can only be stamped once it has booted
      await frame.locator('iframe.embed-frame').evaluate(el => {
        el.__morphTestStamp = 'iframe-alive'
      })

      // Trigger an initial update so initializeLazyVideos runs and adds data-booted
      await page.getByRole('textbox', { name: 'Label' }).fill('First update')
      await syncLV(page)
      await expect(frame.locator('.morph-label')).toContainText('First update')
      await expect(frame.locator('[data-smart-video][data-booted]')).toHaveCount(1)

      // Stamp a custom property on the <video> to track DOM identity
      await frame.locator('[data-smart-video] video').evaluate(el => {
        el.__morphTestStamp = 'video-alive'
      })

      // Change the label var again to trigger another morphdom update
      await page.getByRole('textbox', { name: 'Label' }).fill('Second update')
      await syncLV(page)

      // Verify the label updated (morphdom worked)
      await expect(frame.locator('.morph-label')).toContainText('Second update')

      // Verify neither element was recreated — both stamps should survive.
      // Compared together so a failure reports both elements.
      const stamps = {
        video: await frame.locator('[data-smart-video] video').evaluate(el => el.__morphTestStamp),
        iframe: await frame.locator('iframe.embed-frame').evaluate(el => el.__morphTestStamp),
      }
      expect(stamps).toEqual({ video: 'video-alive', iframe: 'iframe-alive' })
    })
  })
})
