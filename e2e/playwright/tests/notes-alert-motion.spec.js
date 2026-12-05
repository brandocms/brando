import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'

test.beforeEach(async ({ page }) => {
  // A transition's rendered value only advances when the browser paints a
  // frame, which a loaded runner may not do for a hundred milliseconds or
  // more. This seeks the CSS transitions just started on `elements` (or their
  // ::backdrop) to their midpoint, so a style read afterwards is a value from
  // the middle of the motion, whatever the frame rate.
  await page.addInitScript(() => {
    window.seekTransitionsToMidpoint = elements => {
      const transitions = document.getAnimations().filter(animation =>
        animation instanceof CSSTransition && elements.includes(animation.effect.target))

      for (const transition of transitions) {
        transition.currentTime = transition.effect.getComputedTiming().duration / 2
      }

      return transitions.map(transition => ({
        property: transition.transitionProperty,
        pseudoElement: transition.effect.pseudoElement,
        to: transition.effect.getKeyframes().at(-1)[transition.transitionProperty.replace(/-./g, s => s[1].toUpperCase())]
      }))
    }
  })
  await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
  await page.emulateMedia({ reducedMotion: 'no-preference' })
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await page.evaluate(() => document.body.removeAttribute('data-env'))
})

async function sharePreview(page) {
  await page.getByRole('button', { name: 'Mer', exact: true }).click()
  await page.getByRole('button', { name: 'Del forhåndsvisning', exact: true }).click()
  const dialog = page.getByRole('dialog', { name: 'Delbar link', exact: true })
  await expect(dialog).toBeVisible()
  await expect.poll(() => dialog.evaluate(el => Number(getComputedStyle(el, '::backdrop').opacity))).toBe(1)
  return dialog
}

// Opened three times, and closed with OK, the backdrop and Escape.
test('share-preview alert fades its panel and backdrop when closed with OK, the backdrop or Escape', async ({ page }) => {
  for (const action of ['OK', 'backdrop', 'Escape']) {
    const dialog = await sharePreview(page)
    await dialog.evaluate((el, action) => {
      window.alertExitSample = null
      // Registered after the alert's own listeners, so the exit has begun.
      el.addEventListener(action === 'Escape' ? 'cancel' : 'click', () => {
        const closedAt = performance.now()
        const transitions = window.seekTransitionsToMidpoint([el])
        window.alertExitSample = {
          connected: el.isConnected,
          open: el.open,
          transitions,
          panel: Number(getComputedStyle(el).opacity),
          backdrop: Number(getComputedStyle(el, '::backdrop').opacity),
          leave: (value => parseFloat(value) * (value.endsWith('ms') ? 1 : 1000))(
            getComputedStyle(el).getPropertyValue('--motion-leave').trim())
        }
        el.addEventListener('close', () => {
          window.alertExitSample.closedAfter = performance.now() - closedAt
        }, { once: true })
      }, { once: true })
    }, action)

    if (action === 'OK') await dialog.getByRole('button', { name: 'OK', exact: true }).click()
    else if (action === 'Escape') await page.keyboard.press('Escape')
    else await page.mouse.click(5, 5)

    await expect.poll(() => page.evaluate(() => window.alertExitSample)).not.toBeNull()
    const exit = await page.evaluate(() => window.alertExitSample)
    expect(exit.connected).toBe(true)
    expect(exit.open).toBe(true)
    // Panel and backdrop both fade out, and are partly visible midway.
    expect(exit.transitions).toContainEqual({ property: 'opacity', pseudoElement: null, to: '0' })
    expect(exit.transitions).toContainEqual({ property: 'opacity', pseudoElement: '::backdrop', to: '0' })
    expect(exit.panel).toBeGreaterThan(0)
    expect(exit.panel).toBeLessThan(1)
    expect(exit.backdrop).toBeGreaterThan(0)
    expect(exit.backdrop).toBeLessThan(1)
    await expect(dialog).toHaveCount(0)
    // It stayed in the top layer until the fade had run its course.
    expect(exit.leave).toBeGreaterThan(1)
    expect(await page.evaluate(() => window.alertExitSample.closedAfter)).toBeGreaterThanOrEqual(exit.leave - 1)
  }
})

test('shared alerts close immediately with reduced motion', async ({ page }) => {
  await page.emulateMedia({ reducedMotion: 'reduce' })
  const dialog = await sharePreview(page)
  expect(await dialog.evaluate(el => {
    el.querySelector('button').click()
    return el.open
  })).toBe(false)
  await expect(dialog).toHaveCount(0)
})

test('confirmation keeps the first decision and performs its action once after closing', async ({ page }) => {
  // Exercise the real delegated data-confirm handler without deleting a fixture.
  await page.evaluate(() => {
    window.confirmedActions = 0
    const button = document.createElement('button')
    button.id = 'motion-confirm-action'
    button.dataset.confirm = 'Bekreft handlingen'
    button.dataset.confirmOk = 'Fortsett'
    button.dataset.confirmCancel = 'Avbryt'
    button.textContent = 'Bekreft handlingen'
    button.addEventListener('click', () => { window.confirmedActions++ })
    document.body.appendChild(button)
    button.click()
  })
  const dialog = page.getByRole('dialog', { name: 'Bekreft handlingen', exact: true })
  await expect.poll(() => dialog.evaluate(el => Number(getComputedStyle(el).opacity))).toBe(1)
  const during = await dialog.evaluate(el => {
    el.querySelector('.is-primary').click()
    el.querySelector('.is-primary').click()
    el.dispatchEvent(new Event('cancel', { cancelable: true }))
    return { open: el.open, actions: window.confirmedActions }
  })
  expect(during).toEqual({ open: true, actions: 0 })
  await expect(dialog).toHaveCount(0)
  await expect.poll(() => page.evaluate(() => window.confirmedActions)).toBe(1)
})

// At 1440px, then at 390px, each width opening the composer and typing its
// own draft.
test('Notes slides in and out at 1440px and 390px and retains a draft through reversal', async ({ page }) => {
  const trigger = page.locator('.form-tool-notes')
  const panel = page.locator('.notes-panel')
  const inner = panel.locator('.notes-panel-inner')
  const draft = panel.locator('.note-composer textarea')

  // The panel's geometry and opacity midway through the motion a click
  // starts. LiveView applies the panel's class change on the next frame.
  const sampleAfterClick = button => button.evaluate(el => new Promise(resolve => {
    const panel = document.querySelector('.notes-panel')
    const inner = panel.querySelector('.notes-panel-inner')
    new MutationObserver((_, observer) => {
      observer.disconnect()
      const transitions = window.seekTransitionsToMidpoint([panel, inner])
      const box = panel.getBoundingClientRect()
      resolve({ transitions, width: box.width, x: box.x, opacity: Number(getComputedStyle(inner).opacity) })
    }).observe(panel, { attributeFilter: ['class'] })
    el.click()
  }))

  const expectMidway = (sample, to, width) => {
    expect(sample.transitions).toContainEqual({ property: 'opacity', pseudoElement: null, to })
    expect(sample.opacity).toBeGreaterThan(0)
    expect(sample.opacity).toBeLessThan(1)
    if (width > 768) {
      expect(sample.width).toBeGreaterThan(0)
      expect(sample.width).toBeLessThan(380)
    } else {
      expect(sample.x).toBeGreaterThan(0)
      expect(sample.x).toBeLessThan(width)
    }
  }

  for (const width of [1440, 390]) {
    await page.setViewportSize({ width, height: 1000 })
    await page.emulateMedia({ reducedMotion: 'no-preference' })
    await expect(panel).toBeHidden()

    expectMidway(await sampleAfterClick(trigger), '1', width)
    await expect(inner).toHaveCSS('opacity', '1')
    await expect(draft).toHaveCount(0)
    await panel.getByRole('button', { name: 'Notat på oppføringen', exact: true }).click()
    await draft.fill(`Behold dette utkastet, ${width}`)

    expectMidway(await sampleAfterClick(panel.getByRole('button', { name: 'Lukk notater', exact: true })), '0', width)
    await expect(panel).toBeHidden()
    await expect(trigger).toBeFocused()

    await trigger.click()
    await expect(inner).toHaveCSS('opacity', '1')
    // A second toggle reverses the closing transition from its painted position.
    await trigger.evaluate(el => new Promise(resolve => {
      el.click()
      setTimeout(() => { el.click(); resolve() }, 60)
    }))
    await expect(inner).toHaveCSS('opacity', '1')
    await expect(draft).toHaveValue(`Behold dette utkastet, ${width}`)
    await expect(trigger).toHaveAttribute('aria-expanded', 'true')

    await page.emulateMedia({ reducedMotion: 'reduce' })
    await panel.getByRole('button', { name: 'Lukk notater', exact: true }).click()
    await expect(panel).toBeHidden({ timeout: 150 })
    await trigger.click()
    await expect(inner).toHaveCSS('opacity', '1', { timeout: 150 })

    await panel.locator('.note-composer').getByRole('button', { name: 'Avbryt', exact: true }).click()
    await expect(draft).toHaveCount(0)
    await panel.getByRole('button', { name: 'Lukk notater', exact: true }).click()
  }
})
