import { Locator, Page, errors, expect } from '@playwright/test'
import Crypto from 'crypto'

const randomString = (size = 21) => Crypto.randomBytes(size).toString('base64').slice(0, size)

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

// The two client-side timers the block editor runs before it talks to the
// server. Both are plain `setTimeout`s in `assets/src/hooks/Block/index.js` with
// nothing observable to wait on, so a test cannot avoid sleeping past them —
// but it can sleep past *only* them and let `syncLV` cover everything after,
// which is the part that actually varies with machine speed. Keep these in step
// with the hook.
const BLOCK_DEBOUNCE_MS = 300 // phx-debounce on block inputs
const BLOCK_SHIP_SETTLE_MS = 400 // SETTLE_MS in the Block hook — focusout settles

// Wait until a block edit has been debounced, pushed, and answered.
//
// The sleep is not removed — it is narrowed to the one interval that has to be
// slept through, named after the timer it mirrors, and followed by `syncLV`.
// Callers used to sit on a flat `waitForTimeout(600)` covering both the
// debounce and the round trip; only the first of those is un-observable.
// `syncLV` alone is not enough either: while the debounce is still counting
// down nothing is in flight, so it returns immediately and the caller races the
// push.
const awaitBlockDebounce = async page => {
  await page.waitForTimeout(BLOCK_DEBOUNCE_MS + 50)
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

// Take the browser offline. NOT a lost connection, for LiveView: step 2 below
// closes the socket from the page, the server answers that close with code
// 1000, and LiveView reloads the page on a clean close, so nothing rejoins
// and no form is recovered. For a lost connection, which rejoins with a new
// process and recovers the forms, use `dropConnection`.
//
// Two steps, and both are needed:
//
//  1. `setOffline` stops new requests, so LiveSocket's reconnect attempts fail
//     for as long as we stay offline — the partition is real, not simulated by
//     asking the client to hold still.
//  2. An *established* websocket does not notice `setOffline` at all. It dies on
//     the next missed heartbeat, 30 seconds out, which is far too slow for a
//     spec. Closing the transport directly makes the drop land immediately.
//
// Step 2 is deliberately NOT `liveSocket.disconnect()`, which is the whole
// difference from the cooperative test: `disconnect()` is the client agreeing
// to stop, and it disarms auto-reconnect. Closing `conn` is the socket dying
// underneath LiveSocket with reconnection still armed — LiveSocket discovers
// the loss, fires `disconnected()` on every hook, and starts retrying into a
// network that is not there.
//
// The close code is explicit. Up to Phoenix 1.8.15 the reconnect timer was
// armed only when `closeCode !== 1000`, and a bare `conn.close()` requests
// exactly 1000, a clean, deliberate shutdown. Since 1.8.16 any close the socket
// did not start itself reconnects, whatever its code; 4000 (the private
// application range) still says what this helper means, and does not depend on
// step 1 having aborted the transport first.
const goOffline = async page => {
  await page.context().setOffline(true)
  await page.evaluate(() =>
    window.liveSocket.getSocket().conn.close(4000, 'e2e: simulated network loss')
  )
  await expect(page.locator('.phx-connected').first()).toBeHidden({ timeout: 15000 })
}

// Let the retries through. LiveSocket reconnects on its own schedule — nothing
// here tells it to, which is what makes the round trip a real one.
const goOnline = async page => {
  await page.context().setOffline(false)
  await syncLV(page, 30000)
}

// A lost connection, the way sleep or a network change loses it: the socket
// dies without a clean close, LiveSocket keeps retrying, and the retries are
// refused until `restoreConnection`. LiveView then rejoins with a new server
// process, recovers the forms, and its hooks get `disconnected()` and
// `reconnected()`.
//
// Closing the socket from the page cannot do this: the server answers the
// close with code 1000, and LiveView reloads the page on a clean close (as
// it does under `goOffline`). So the page's LiveView socket goes through
// Playwright, which can close the page's side with a code of its own. Call
// `routeLiveSocket` before the page loads.
const liveConnection = page => (page.__liveConnection ??= { refused: false, sockets: new Set() })

const routeLiveSocket = async page => {
  const live = liveConnection(page)
  await page.routeWebSocket(/\/live\/websocket/, ws => {
    if (live.refused) return ws.close({ code: 4001, reason: 'e2e: connection lost' })
    const server = ws.connectToServer()
    live.sockets.add({ ws, server })
  })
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
const restoreConnection = async page => {
  liveConnection(page).refused = false
  await syncLV(page, 30000)
}

// this function executes the given code inside the liveview that is responsible
// for the given selector; it uses private phoenix live view js functions, so it could
// break in the future
// we handle the evaluation in a LV hook
const evalLV = async (page, code, selector = '[data-phx-main]') =>
  await page.evaluate(
    ([code, selector]) => {
      return new Promise(resolve => {
        window.liveSocket.main.withinTargets(selector, (targetView, targetCtx) => {
          targetView.pushEvent(
            'event',
            document.body,
            targetCtx,
            'sandbox:eval',
            { value: code },
            {},
            ({ result }) => resolve(result)
          )
        })
      })
    },
    [code, selector]
  )

// executes the given code inside a new process
// (in context of a plug request)
const evalPlug = async (request, code) => {
  return await request
    .post('/eval', {
      data: { code },
    })
    .then(resp => resp.json())
}

const attributeMutations = (page, selector) => {
  // this is a bit of a hack, basically we create a MutationObserver on the page
  // that will record any changes to a selector until the promise is awaited
  //
  // we use a random id to store the resolve function in the window object
  const id = randomString(24)
  // this promise resolves to the mutation list
  const promise = page.locator(selector).evaluate((target, id) => {
    return new Promise(resolve => {
      const mutations = []
      let observer
      window[id] = () => {
        if (observer) observer.disconnect()
        resolve(mutations)
        delete window[id]
      }
      // https://developer.mozilla.org/en-US/docs/Web/API/MutationObserver
      observer = new MutationObserver((mutationsList, _observer) => {
        mutationsList.forEach(mutation => {
          if (mutation.type === 'attributes') {
            mutations.push({
              attr: mutation.attributeName,
              oldValue: mutation.oldValue,
              newValue: mutation.target.getAttribute(mutation.attributeName),
            })
          }
        })
      }).observe(target, { attributes: true, attributeOldValue: true })
    })
  }, id)

  return () => {
    // we want to stop observing!
    page.locator(selector).evaluate((_target, id) => window[id](), id)
    // return the result of the initial promise
    return promise
  }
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

// Get the preview iframe frame locator
const getPreviewFrame = page => {
  return page.frameLocator('.live-preview-wrapper iframe')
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
  randomString,
  syncLV,
  withRealMotion,
  awaitBlockDebounce,
  awaitBlockShip,
  goOffline,
  goOnline,
  routeLiveSocket,
  dropConnection,
  restoreConnection,
  evalLV,
  evalPlug,
  attributeMutations,
  dragAndDrop,
  toggleLivePreview,
  getPreviewFrame,
  waitForPreviewReady,
  waitForPreviewUpdate,
  setPreviewDevice,
  fillSlugSource,
  keepDuplicateUploads,
  expectCanvasOverlayAligned,
  mediaMenu,
  mediaMenuButton,
  setEntryStatus
}
