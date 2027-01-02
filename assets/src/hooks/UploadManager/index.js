import { trackUpload, updateUpload, uploadTargetKey } from '../shared/uploadProgress.js'
import { handOver, settleUpload } from '../shared/mediaDropHandover.js'

/**
 * UploadManager — hook mounted on the sticky BrandoAdmin.UploadManager LiveView.
 *
 * Registers the global `window.BrandoUploads` bridge that UploadTrigger hooks
 * (and programmatic callers) use to hand File objects into the manager:
 *
 *   window.BrandoUploads.enqueue(files, target, handover)
 *
 * `handover`, optional: the media drop that handed the files to their field
 * (`shared/mediaDropHandover`), told when each file's upload settles.
 *
 * The bridge shim is registered at module scope (import time) so calls that
 * happen before the manager hook mounts are buffered and flushed on mount.
 *
 * Flow per enqueue:
 *   1. pushEvent("intake") with file metadata + target → server replies with
 *      a decision per file ({ref, transport} or {error}).
 *   2. Accepted files are renamed to "<ref>::<name>" (entry↔item matching,
 *      see "Server transport" in .claude/skills/brando-uploads/architecture.md)
 *      and pushed into the manager's own allow_upload(:queue) via this.upload().
 */

if (!window.BrandoUploads) {
  window.BrandoUploads = {
    _hook: null,
    _buffer: [],

    enqueue(files, target, handover = null) {
      target = { ...target, scope_token: document.querySelector("[data-authorization-upload]")?.dataset.authorizationUpload || null }
      const fileList = Array.from(files)
      if (!fileList.length) return

      if (this._hook) {
        this._hook.enqueueFiles(fileList, target, handover)
      } else {
        this._buffer.push([fileList, target, handover])
      }
    },

    _attach(hook) {
      this._hook = hook
      const buffered = this._buffer.splice(0)
      buffered.forEach(([files, target, handover]) => hook.enqueueFiles(files, target, handover))
    },

    _detach(hook) {
      if (this._hook === hook) this._hook = null
    },

    // Whether a file is on its way, or waits for the manager: it goes with the page
    get pending() { return this._buffer.length > 0 || !!this._hook?.pending() },

    // External transports (Mux/Bunny/Cloudflare provider hooks) — track in the drawer for
    // visibility. Returns a ref, or null when the manager isn't mounted
    // (callers must guard).
    trackExternal(filename, size, requestRef = null) {
      const generatedRef = window.crypto?.randomUUID?.() || Math.random().toString(36).slice(2, 12)
      const ref = requestRef || `ext-${generatedRef}`
      if (this._hook) this._hook.pushEvent('external_track', { ref, filename, size: size || 0 })
      return ref
    },

    externalProgress(ref, progress) {
      if (ref && this._hook) this._hook.pushEvent('external_progress', { ref, progress: Math.round(progress) })
    },

    externalComplete(ref) {
      if (ref && this._hook) this._hook.pushEvent('external_complete', { ref })
    },

    externalError(ref, message) {
      if (ref && this._hook) this._hook.pushEvent('external_error', { ref, message })
    },
  }
}

function cancelled(ref) {
  updateUpload(ref, { status: 'cancelled' })
  settleUpload(ref, { status: 'cancelled' })
}

export default (app) => ({
  mounted() {
    this._directXhrs = {}

    // Transfer scheduler — at most maxConcurrentTransfers files move at once
    // (config :brando, Brando.Uploads, max_concurrent_transfers: N). Applies
    // to both server uploads and direct PUTs. The manager releases server
    // slots on consumption, failure or cancellation. Reconnecting drops old
    // server transfers. Direct PUTs release their slots locally.
    this._maxTransfers = Math.max(1, parseInt(this.el.dataset.maxConcurrentTransfers || '3', 10) || 3)
    this._transferQueue = []
    this._activeTransfers = new Map()
    this._activeGroups = new Map()
    // What the manager hasn't answered: of what was chosen, or didn't come up, and of files
    // that are in the storage
    this._unanswered = new Set()
    this._stored = new Set()

    // A timeout removes UploadEntry's update listener before the manager
    // replies with an error or a concurrent cancellation. Keep other files.
    const untrack = ref => {
      const queue = this.el.querySelector('input[name="queue"]')?.phxPrivate
      if (queue?.files) queue.files = queue.files.filter(file => !file.name.startsWith(`${ref}::`))
    }

    this.handleEvent('b:uploads:state', ({ ref, ...state }) => {
      if (state.status === 'error') untrack(ref)
      updateUpload(ref, state)
      settleUpload(ref, state)
    })

    this.handleEvent('b:uploads:released', ({ ref }) => this.releaseSlot(ref))

    this.handleEvent('b:uploads:cancel', ({ ref }) => {
      untrack(ref)
      cancelled(ref)
      this._transferQueue = this._transferQueue.filter((task) => task.ref !== ref)
      const xhr = this._directXhrs[ref]
      if (xhr) {
        xhr.abort()
        delete this._directXhrs[ref]
      }
      this.releaseSlot(ref)
    })

    window.BrandoUploads._attach(this)
  },

  reconnected() {
    // A remounted manager has no intake records or upload channels for the
    // old server transfers. Drop waiting ones before freeing any slots.
    // Direct PUTs have their own persisted intents and can still complete.
    let dropped = this._unanswered.size
    this._unanswered.clear()
    for (const ref of this._stored) this.stored(ref)
    this._transferQueue = this._transferQueue.filter(task => {
      if (task.kind !== 'server') return true
      cancelled(task.ref)
      dropped++
      return false
    })
    for (const [ref, kind] of this._activeTransfers) {
      if (kind !== 'server') continue
      dropped++
      cancelled(ref)
      this.releaseSlot(ref)
    }
    if (dropped) app.toast.notification('error', document.body.dataset.uploadLost)
  },

  pending() {
    return this._unanswered.size + this._transferQueue.length + this._activeTransfers.size > 0
  },

  destroyed() {
    Object.values(this._directXhrs).forEach((xhr) => xhr.abort())
    this._directXhrs = {}
    this._transferQueue = []
    this._activeTransfers = new Map()
    this._activeGroups = new Map()
    window.BrandoUploads._detach(this)
  },

  enqueueFiles(files, target, handover = null) {
    const fileMetas = files.map((file, index) => ({
      index,
      name: file.name,
      size: file.size,
      type: file.type,
    }))

    this._unanswered.add(fileMetas)
    this.pushEvent('intake', { files: fileMetas, target }, (reply) => {
      this._unanswered.delete(fileMetas)
      if (!reply || !reply.decisions) return

      reply.decisions.forEach((decision) => {
        trackUpload(decision.ref, target, {
          filename: files[decision.index]?.name,
          status: decision.error ? 'error' : 'queued',
          error: decision.error || null,
        })
        if (handover) handOver(decision.ref, handover)
        if (decision.error) {
          settleUpload(decision.ref, { status: 'error', error: decision.error })
          console.warn(`[UploadManager] rejected "${files[decision.index]?.name}": ${decision.error}`)
          return
        }

        const file = files[decision.index]
        if (!file) return

        if (decision.transport === 'direct') {
          this.scheduleTransfer({ ref: decision.ref, kind: 'direct', file, decision, group: target.kind?.endsWith('_gallery') ? uploadTargetKey(target) : null })
        } else {
          const tagged = new File([file], `${decision.ref}::${file.name}`, { type: file.type })
          this.scheduleTransfer({ ref: decision.ref, kind: 'server', file: tagged, group: target.kind?.endsWith('_gallery') ? uploadTargetKey(target) : null })
        }
      })
    })
  },

  scheduleTransfer(task) {
    this._transferQueue.push(task)
    this.pumpTransfers()
  },

  pumpTransfers() {
    while (this._activeTransfers.size < this._maxTransfers && this._transferQueue.length > 0) {
      // Keep each gallery's insertion order; unrelated fields still transfer in parallel.
      const index = this._transferQueue.findIndex(task => !task.group || !Array.from(this._activeGroups.values()).includes(task.group))
      if (index === -1) break
      const [task] = this._transferQueue.splice(index, 1)
      this._activeTransfers.set(task.ref, task.kind)
      if (task.group) this._activeGroups.set(task.ref, task.group)

      if (task.kind === 'server') {
        this.upload('queue', [task.file])
      } else {
        this.directUpload(task.file, task.decision)
      }
    }
  },

  releaseSlot(ref) {
    this._activeGroups.delete(ref)
    if (this._activeTransfers.delete(ref)) {
      this.pumpTransfers()
    }
  },

  timeoutEntry(entryRef) {
    const queue = this.el.querySelector('input[name="queue"]')
    if (!queue?.dataset.phxActiveRefs?.split(',').includes(entryRef)) return false
    this.pushEvent('cancel_item', { entry_ref: entryRef, reason: 'timeout' }, () => {})
    return true
  },

  // The manager finds it by what it wrote down when it gave the URL, also a new one
  stored(ref) {
    this._stored.add(ref)
    this.pushEvent('direct_complete', { ref }, () => {
      this._stored.delete(ref)
      this.releaseSlot(ref)
    })
  },

  // Client-direct transport: PUT the bytes straight to the presigned URL with
  // exactly the headers the server signed. This includes Content-Type and may
  // include x-amz-acl for S3-compatible providers configured to use ACLs.
  directUpload(file, decision) {
    const { ref, upload_url, upload_headers = {} } = decision
    const xhr = new XMLHttpRequest()
    this._directXhrs[ref] = xhr

    xhr.upload.addEventListener('progress', (e) => {
      if (e.lengthComputable) {
        this.pushEvent('direct_progress', { ref, progress: Math.round((e.loaded / e.total) * 100) })
      }
    })

    xhr.addEventListener('load', () => {
      delete this._directXhrs[ref]
      if (xhr.status >= 200 && xhr.status < 300) {
        this.stored(ref)
      } else {
        this.releaseSlot(ref)
        this.pushEvent('direct_error', { ref, message: `Upload failed (HTTP ${xhr.status})` })
      }
    })

    xhr.addEventListener('error', () => {
      delete this._directXhrs[ref]
      this.releaseSlot(ref)
      this._unanswered.add(ref)
      this.pushEvent('direct_error', { ref, message: 'Upload failed (network or bucket CORS error)' }, () => this._unanswered.delete(ref))
    })

    xhr.addEventListener('abort', () => {
      delete this._directXhrs[ref]
      this.releaseSlot(ref)
    })

    xhr.open('PUT', upload_url)
    Object.entries(upload_headers).forEach(([header, value]) => xhr.setRequestHeader(header, value))
    xhr.send(file)
  },
})
