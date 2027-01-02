import { Locator, Page, errors, expect } from '@playwright/test'

// Runs in the page: what keeps its LiveViews from being settled, empty when
// they are. The first connected LiveView must be visible, as Playwright's
// `toBeVisible` judges it, so a page without one never counts as settled.
// Every LiveView counts, not just the first: the sticky nav joins after the
// page view, and a click on its server render before then is lost.
const unsettledLiveViews = () => {
  const visible = el => {
    const style = getComputedStyle(el)
    if (style.display === 'contents') {
      return [...el.childNodes].some(child => {
        if (child.nodeType === Node.ELEMENT_NODE) return visible(child)
        if (child.nodeType !== Node.TEXT_NODE) return false
        const range = document.createRange()
        range.selectNode(child)
        const rect = range.getBoundingClientRect()
        return rect.width > 0 && rect.height > 0
      })
    }
    if (!el.checkVisibility() || style.visibility !== 'visible') return false
    const rect = el.getBoundingClientRect()
    return rect.width > 0 && rect.height > 0
  }
  const describe = els => els.map(el => (el.id ? `#${el.id}` : el.tagName.toLowerCase())).join(', ')

  const unsettled = []
  const connected = document.querySelector('.phx-connected')
  if (!connected) unsettled.push('no LiveView is connected (.phx-connected)')
  else if (!visible(connected)) unsettled.push(`the first connected LiveView is hidden: ${describe([connected])}`)

  const joining = [...document.querySelectorAll('[data-phx-session]:not(.phx-connected)')]
  if (joining.length) unsettled.push(`LiveViews not connected: ${describe(joining)}`)

  for (const type of ['change', 'click', 'submit']) {
    const loading = [...document.querySelectorAll(`.phx-${type}-loading`)]
    if (loading.length) unsettled.push(`.phx-${type}-loading on ${describe(loading)}`)
  }
  return unsettled
}

// What `promise` resolves to, or `fallback` once `ms` have passed. A page whose
// main thread is blocked (an open dialog, a busy loop) never answers, and
// Playwright then keeps waiting past the timeout it was given.
const answeredWithin = (promise, ms, fallback) => {
  let timer
  const limit = new Promise(resolve => {
    timer = setTimeout(() => resolve(fallback), ms)
  })
  return Promise.race([promise, limit]).finally(() => clearTimeout(timer))
}

// Wait until every LiveView on the page has joined and has no change, click or
// submit event in flight. One check in the page, repeated every animation
// frame, so a settled page answers in one round trip and a busy one as soon as
// it settles. The timeout defaults to 15s for image uploads and other slow
// operations; when it runs out, the error names what was still unsettled.
const syncLV = async (page, timeout = 15000) => {
  const wait = page
    .waitForFunction(`(${unsettledLiveViews})().length === 0`, undefined, { polling: 'raf', timeout })
    .then(
      () => true,
      error => {
        if (error instanceof errors.TimeoutError) return false
        throw error
      }
    )
  if (await answeredWithin(wait, timeout + 1000, false)) return

  const message = `syncLV: LiveViews not settled after ${timeout}ms`
  const unsettled = await answeredWithin(
    page.evaluate(unsettledLiveViews).catch(checkError => [`checking again failed: ${checkError.message}`]),
    2000,
    null
  )
  if (!unsettled) throw new Error(`${message}; the page did not answer a check for the cause`)
  throw new Error(`${message}: ${unsettled.join('; ') || 'settled just after the timeout'}`)
}

// Resolves when the form's next save is done: written, and the entry read back.
// Call it before the save, and not for one that leaves the page.
const entrySaved = page => page.evaluate(() => new Promise(resolve => {
  const listen = ({ detail }) => {
    if (!detail.saved) return
    window.removeEventListener('phx:b:recovery', listen)
    resolve()
  }
  window.addEventListener('phx:b:recovery', listen)
}))

// The server has stored everything typed on the page: the page holds nothing it
// hasn't heard of, and the form says so. The page alone tells of the last
// keystroke, which the server may not have got yet, and it does in the next frame:
// that is when LiveView puts the class on.
const workStored = async (page, timeout = 25000) => {
  await page.evaluate(() => new Promise(requestAnimationFrame))
  await expect(page.locator('.draft-pending')).toHaveCount(0, { timeout })
  await expect(page.getByTestId('draft-status')).toContainText('Recovery copy saved at', { timeout })
}

const INPUT_DEBOUNCE_MS = 120 // BrandoAdmin.Utils.input_debounce/1
const BLOCK_SHIP_SETTLE_MS = 400 // SETTLE_MS in the Block hook — focusout settles

// The entry and block inputs share a debounce. Nothing is in flight for
// syncLV to observe until it expires. Let syncLV cover the round trip.
const awaitFieldDebounce = async page => {
  await page.waitForTimeout(INPUT_DEBOUNCE_MS + 50)
  await syncLV(page)
}

// Wait until a blur has settled: presence has cleared and the block has taken
// the other editors' changes it held back while it was in use.
//
// Replaces flat 1200–1500ms sleeps. The receiving side is not covered here on
// purpose — assert it with a retrying `expect` on the *other* page, which is
// event-driven by construction and reports what was actually there when it gave
// up, instead of a sleep that says only "still not equal".
const awaitBlockShip = async page => {
  await page.waitForTimeout(BLOCK_SHIP_SETTLE_MS + 50)
  await syncLV(page)
}

// A lost connection, the way sleep or a network change loses it: the socket
// dies without a clean close, LiveSocket keeps retrying, and the retries are
// refused until `restoreConnection`. LiveView then rejoins with a new server
// process, recovers the forms, and its hooks get `disconnected()` and
// `reconnected()`.
//
// Closing the socket from the page cannot do this: the server answers the
// close with code 1000, and LiveView reloads the page on a clean close. So
// the page's LiveView socket goes through Playwright, which can close the
// page's side with a code of its own. Call `routeLiveSocket` before the page
// loads.
const liveConnection = page => (page.__liveConnection ??= { refused: false, sockets: new Set() })

const routeLiveSocket = async page => {
  const live = liveConnection(page)
  let hold = null
  let refuses = false
  const held = []
  await page.routeWebSocket(/\/live\/websocket/, ws => {
    if (live.refused) return ws.close({ code: 4001, reason: 'e2e: connection lost' })
    const server = ws.connectToServer()
    live.sockets.add({ ws, server })
    ws.onMessage(message => {
      const [joinRef, ref, topic, event] = refuses && typeof message === 'string' ? JSON.parse(message) : []
      if (event !== 'phx_join') return server.send(message)
      const response = { reason: 'join crashed' }
      ws.send(JSON.stringify([joinRef, ref, topic, 'phx_reply', { status: 'error', response }]))
    })
    server.onMessage(message => {
      if (hold?.waits && String(message).includes(hold.from)) hold.begin()
      if (hold && !hold.waits) held.push({ text: String(message), send: () => ws.send(message) })
      else ws.send(message)
    })
  })
  return {
    // The server takes no page in, as one that is stopping
    refuseJoins: is => { refuses = is },
    // From the message that has `from` on, what the server sends waits until `release`.
    // Resolves when that one is there.
    holdFrom: from => new Promise(resolve => {
      hold = { from, waits: true, begin() { hold.waits = false; resolve() } }
    }),
    holds: text => held.some(message => message.text.includes(text)),
    // All of it, or what came before the first that has `before`
    release: before => {
      if (!before) hold = null
      const first = before ? held.findIndex(({ text }) => text.includes(before)) : held.length
      held.splice(0, first).forEach(({ send }) => send())
    },
    // What the server sends no longer reaches the page, which goes on sending
    deafen: () => live.sockets.forEach(({ server }) => server.onMessage(() => {})),
    // The same once the server has said `last`. Resolves when it has said `unheard`.
    deafenAfter: (last, unheard) => new Promise(resolve => live.sockets.forEach(({ ws, server }) => {
      let deaf = false
      server.onMessage(message => {
        const text = String(message)
        if (!deaf) ws.send(message)
        else if (text.includes(unheard)) resolve()
        deaf ||= text.includes(last)
      })
    })),
  }
}

const dropConnection = async page => {
  const live = liveConnection(page)
  live.refused = true
  for (const { ws, server } of live.sockets) {
    await ws.close({ code: 4001, reason: 'e2e: connection lost' })
    await server.close()
  }
  live.sockets.clear()
  await expect(page.locator('.phx-connected').first()).toBeHidden({ timeout: 15000 })
}

// Let LiveSocket's retries through again (see `dropConnection`).
const allowConnection = page => { liveConnection(page).refused = false }
const restoreConnection = async page => {
  allowConnection(page)
  await syncLV(page, 30000)
}

// The keys that move the caret in a text: to the ends of its line, and of all of it. On
// macOS, End and Home scroll the page and leave the caret where it is.
const caretTo = process.platform === 'darwin'
  ? { lineStart: 'Meta+ArrowLeft', lineEnd: 'Meta+ArrowRight', start: 'Meta+ArrowUp', end: 'Meta+ArrowDown' }
  : { lineStart: 'Home', lineEnd: 'End', start: 'ControlOrMeta+Home', end: 'ControlOrMeta+End' }

// Presses `key` in a rich text that may not have the focus. ProseMirror puts its own caret
// back 20 ms after it gets that, over a key it hasn't heard of by then. Nobody is so quick,
// but a test is. Of two such timers the first is set by the focus.
const putCaret = async (editor, key) => {
  await editor.evaluate(el => new Promise(settled => {
    el.focus()
    setTimeout(settled, 20)
  }))
  await editor.press(key)
}

export async function dragAndDrop(page, dragLocator, dropLocator, targetPosition) {
  const dragBoundingBox = await dragLocator.boundingBox()
  const dropBoundingBox = await dropLocator.boundingBox()

  // moving the mouse to the center of the drag HTML element
  await page.mouse.move(
    dragBoundingBox.x + dragBoundingBox.width / 2,
    dragBoundingBox.y + dragBoundingBox.height / 2
  )

  // activating the drag action
  await page.mouse.down()

  await page.waitForTimeout(100)

  // if targetPosition is undefined, defining the center of the
  // drop HTML element as the target position
  const targetX = targetPosition?.x || dropBoundingBox.x + dropBoundingBox.width / 2
  const targetY = targetPosition?.y || dropBoundingBox.y + dropBoundingBox.height / 2

  // moving the mouse to the (targetX, targetY) coordinates of the
  // drop element
  await page.mouse.move(targetX, targetY)
  await page.waitForTimeout(100)
  // releasing the mouse and terminating the drop option
  await page.mouse.up()
}

// Toggle live preview on/off - clicks the eye icon in form tab builtins
const toggleLivePreview = async page => {
  const wasOpen = await page.locator('.live-preview-wrapper').isVisible()
  const btn = page.locator('.form-tab-builtins button.live-preview-toggle')
  await btn.scrollIntoViewIfNeeded()
  await btn.click()
  await syncLV(page)
  const choices = page.getByRole('group', { name: 'Preview as' })
  if (await choices.isVisible()) {
    if (wasOpen) await choices.getByRole('button', { name: 'Close preview', exact: true }).click()
    else await choices.locator('.preview-choice').first().click()
    await syncLV(page)
  }
}

// Points at something in the preview. After the preview has been resized,
// Chromium can send the pointer to the page around the frame: for a moment, and
// at the frame's bottom edge until it is drawn again. So the target is brought to
// the middle, and pointed at until the pointer reaches it.
async function hoverPreviewContent(target, options) {
  await target.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }))
  await expect.poll(async () => {
    await target.hover(options)
    return target.evaluate(el => el.matches(':hover'))
  }).toBe(true)
}

async function clickPreviewContent(target, options) {
  await hoverPreviewContent(target, options)
  await target.click(options)
}

// Get the preview iframe frame locator
const getPreviewFrame = page => {
  return page.frameLocator('.live-preview-wrapper iframe')
}

// Register before opening the iframe or popup. Live patches can repair a
// stale first document before an assertion sees it in the rendered page.
const waitForPreviewDocument = async page => {
  const response = await page.context().waitForEvent('response', response =>
    response.request().resourceType() === 'document' && new URL(response.url()).pathname === '/__livepreview')
  expect(response.ok()).toBe(true)
  return response.text()
}

// Wait for preview to be ready after enabling
const waitForPreviewReady = async page => {
  await page.locator('.live-preview-wrapper iframe').waitFor({ state: 'visible', timeout: 30000 })

  // The iframe is visible well before the preview has rendered into it, so wait
  // for actual content rather than sleeping. The fixed 300ms this replaced was
  // tuned on a dev machine and ran out on a slower CI runner — after a
  // LiveSocket reconnect the iframe is recreated and re-rendered from scratch,
  // and the assertion that followed would find an empty document.
  await page
    .frameLocator('.live-preview-wrapper iframe')
    .locator('body *')
    .first()
    .waitFor({ state: 'attached', timeout: 30000 })
}

// Wait for preview update after making a change.
//
// `syncLV` only settles the parent LiveView, which is the side that *broadcasts*
// on the preview channel. The iframe then has to receive that over its own
// socket and morphdom it in, and this used to be covered by a flat 500ms sleep —
// the same bet on machine speed that made the reconnect test fail on CI.
//
// There is no completion signal to wait on: `channel.on('update')` sets
// `is-updated-live-preview` on the first update and never clears it, so it
// cannot distinguish one update from the next. Wait for the frame's DOM to go
// quiet instead — that covers morphdom regardless of how long the round trip
// takes, and returns as soon as it is done rather than always burning 500ms.
//
// Resolves rather than throws if nothing arrives, so a genuine failure surfaces
// as the caller's own assertion with its own message, not an opaque timeout here.
const waitForPreviewUpdate = async page => {
  await syncLV(page)

  await page
    .frameLocator('.live-preview-wrapper iframe')
    .locator('body')
    .evaluate(
      body =>
        new Promise(resolve => {
          const QUIET_MS = 250
          // The morph often lands while `syncLV` is still settling, i.e. before
          // this observer attaches, in which case there is nothing left to see.
          // Keep that path close to the 500ms this replaced rather than burning
          // a long timeout on every such call; when mutations *are* still
          // arriving the quiet timer extends the wait for as long as it needs.
          const FIRST_MUTATION_MS = 750

          let quietTimer = null
          const observer = new MutationObserver(() => {
            clearTimeout(quietTimer)
            clearTimeout(giveUp)
            quietTimer = setTimeout(finish, QUIET_MS)
          })

          const finish = () => {
            observer.disconnect()
            clearTimeout(quietTimer)
            clearTimeout(giveUp)
            resolve()
          }

          // Nothing morphed in: let the caller's assertion do the complaining.
          const giveUp = setTimeout(finish, FIRST_MUTATION_MS)

          observer.observe(body, {
            childList: true,
            subtree: true,
            attributes: true,
            characterData: true
          })
        }),
      undefined,
      { timeout: 30000 }
    )
}

// Click a device size button in live preview (desktop, tablet, mobile)
const setPreviewDevice = async (page, device) => {
  // Device buttons use data-live-preview-target attribute with values: desktop, tablet, mobile
  await page.locator(`.live-preview-wrapper button[data-live-preview-target="${device}"]`).click()
  await syncLV(page)
}

// Fill an input that has a slug field connected to it
// Uses pressSequentially to properly trigger the Slug hook's input event listener
const fillSlugSource = async (locator, text) => {
  await locator.click()
  await locator.pressSequentially(text, { delay: 10 })
  await locator.blur()
}

// An image upload of a file the library already has asks, in the upload
// manager, whether to use the existing image (947c92cef). The manager stays
// open over the bottom-right of the page — drawer and modal footers included —
// until that is answered. Keep the uploads, which is what specs written before
// the question expect. Waits for every queued transfer to be stored first: the
// question arrives with the stored upload.
const keepDuplicateUploads = async page => {
  const manager = page.locator('#brando-upload-manager-lv')
  await expect(
    manager.locator('.upload-item.status-queued, .upload-item.status-uploading')
  ).toHaveCount(0, { timeout: 20000 })
  const keep = manager.getByRole('button', { name: /^(Upload anyway|Last opp likevel)$/ })
  for (let pending = await keep.count(); pending > 0; pending--) {
    await keep.first().click()
    await expect(keep).toHaveCount(pending - 1)
  }
}

// The image editor draws the crop frame, grid and focal pin on an overlay canvas
// stacked on top of the image canvas, so the two must occupy the same box. They
// used to drift apart on a viewport change: the overlay was positioned from
// `canvas.offsetLeft` read inside a ResizeObserver callback, which returns the
// pre-resize layout, leaving the frame up to 223px off the image at 390px wide.
// Assert this after every resize, not just on load — that is when it regresses.
const expectCanvasOverlayAligned = async page => {
  await expect
    .poll(() =>
      page.evaluate(() => {
        const canvas = document.querySelector('#image-editor-canvas').getBoundingClientRect()
        const overlay = document.querySelector('#image-editor-overlay').getBoundingClientRect()
        return Math.max(
          Math.abs(canvas.x - overlay.x),
          Math.abs(canvas.y - overlay.y),
          Math.abs(canvas.width - overlay.width),
          Math.abs(canvas.height - overlay.height)
        )
      })
    )
    .toBeLessThanOrEqual(1.5) // rounding only
}

// A media variable in a block keeps its actions behind one menu ("Add" when
// empty, "Change" when set): the menu's trigger, and opening it to click one.
function mediaMenuButton(field) {
  return field.locator('.media-action-menu > button')
}

// The entry heading's status control: a button opening the status radios.
// Chooses by value (`draft`, `pending`, `published`, `disabled`), so it works
// in any admin language, and waits until the form has taken the choice.
async function setEntryStatus(page, status) {
  const trigger = page.getByTestId('status-trigger')
  await trigger.click()
  await expect(trigger).toHaveAttribute('aria-expanded', 'true')
  await page.getByTestId('status-options').locator(`label:has(input[value="${status}"])`).click()
  await expect(trigger).toHaveAttribute('data-status', status)
  await expect(trigger).toHaveAttribute('aria-expanded', 'false')
}

async function mediaMenu(field, action) {
  await mediaMenuButton(field).click()
  await field.locator('.media-field-menu').getByRole('button', { name: action, exact: true }).click()
}

// E2E pages move nothing: the E2E stylesheet cuts CSS motion and
// `prefersReducedMotion()` (assets/src/motion.js) skips Web Animations. A test
// about motion calls this before its first navigation; it marks the body
// `data-real-motion` as soon as it exists, ahead of the app's scripts, so
// page-load motion runs too. Reduced-motion tests opt in as well, so that the
// preference they set is the only thing reducing motion.
const withRealMotion = page =>
  page.addInitScript(() => {
    const mark = () => document.body?.setAttribute('data-real-motion', 'true')
    if (document.body) return mark()
    new MutationObserver((_, observer) => {
      if (!document.body) return
      mark()
      observer.disconnect()
    }).observe(document, { childList: true, subtree: true })
  })

module.exports = {
  syncLV,
  caretTo,
  putCaret,
  withRealMotion,
  awaitFieldDebounce,
  awaitBlockDebounce: awaitFieldDebounce,
  awaitBlockShip,
  entrySaved,
  workStored,
  routeLiveSocket,
  dropConnection,
  allowConnection,
  restoreConnection,
  dragAndDrop,
  toggleLivePreview,
  hoverPreviewContent,
  clickPreviewContent,
  getPreviewFrame,
  waitForPreviewDocument,
  waitForPreviewReady,
  waitForPreviewUpdate,
  setPreviewDevice,
  fillSlugSource,
  keepDuplicateUploads,
  expectCanvasOverlayAligned,
  mediaMenu,
  setEntryStatus
}
