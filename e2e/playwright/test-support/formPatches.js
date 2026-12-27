import { syncLV } from '../utils'

// A tiny diff can still walk every block when LiveView patches a common
// ancestor. Observe the patch roots and the entry inputs actually visited.
export async function recordFormPatches(page, input, { waitForDirty = false } = {}) {
  const recording = await input.evaluateHandle(el => {
    const callbacks = window.liveSocket.domCallbacks
    const { onPatchStart, onBeforeElUpdated } = callbacks
    const edits = { patches: 0, unrelated: [], fields: [], dirty: false }
    const dirty = () => { edits.dirty = true }
    window.addEventListener('phx:b:draft-dirty', dirty)
    callbacks.onPatchStart = root => {
      if (root.contains(el)) edits.patches++
      for (const form of root.querySelectorAll('form[phx-change="validate_block"]')) {
        if (form !== el.form) edits.unrelated.push(form.id)
      }
      onPatchStart(root)
    }
    callbacks.onBeforeElUpdated = (from, to) => {
      if (from.name && from.form?.matches('.main-form')) edits.fields.push(from.name)
      return onBeforeElUpdated(from, to)
    }
    return {
      edits,
      stop() {
        callbacks.onPatchStart = onPatchStart
        callbacks.onBeforeElUpdated = onBeforeElUpdated
        window.removeEventListener('phx:b:draft-dirty', dirty)
        return edits
      }
    }
  })

  return async () => {
    // The reply can precede the fields patch. For a local block change,
    // wait for the op to reach BlockField as well (the draft dirty event).
    await page.waitForFunction(({ recording: { edits }, waitForDirty }) =>
      edits.patches > 0 && (!waitForDirty || edits.dirty), { recording, waitForDirty })
    await syncLV(page)
    const edits = await recording.evaluate(r => r.stop())
    await recording.dispose()
    return edits
  }
}
