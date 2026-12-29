/**
 * Shared machinery for browser-to-provider video uploads (Mux, Bunny,
 * Cloudflare, Vimeo).
 *
 * Every provider follows the same shape: ask the server for a one-time upload
 * destination correlated by `request_ref`, transfer the bytes directly, and
 * report progress/completion/errors back to the owning component. Only the
 * transfer itself differs, so providers supply `startTransfer` and inherit the
 * queue, correlation and teardown from here.
 *
 * Files arrive from three places, all funnelled through `enqueueFiles`:
 *
 * - the hook element's own `<input type="file">` (the "Pick videos" button),
 * - a `brando:enqueue-videos` DOM event carrying `detail.files` — used by
 *   `Brando.TransformerUploader` when a mixed drop is split by media type,
 * - `detail.refs`, an optional parallel array of caller-owned refs. When given,
 *   the ref is used as the `request_ref` so the caller can correlate a file it
 *   already registered server-side with the upload that follows. With
 *   `detail.rowKeys`, a finished upload also says which row its file is for, as
 *   `row_key`: the component can have mounted again since, and knows no ref.
 *
 * Each request's progress is also announced on the hook element as a
 * `brando:video-upload` event, `detail: { ref, status, progress, error }` with
 * status `uploading`, `done` or `error`, for a caller that shows it in place:
 * `Brando.UploadTrigger` on a video field. A `done` carrying an `error` is a
 * file the provider has but the server could not complete. Taken off the
 * page, the hook ends every upload it still has with an `error`, `aborted`.
 * A media drop's handover (`shared/mediaDropHandover`) settles by the same.
 *
 * Transfers run one at a time. Video files are large and each one costs a
 * server round-trip to provision, so a dropped batch of ten uploads in filename
 * order rather than saturating the connection.
 */

import { settleUpload } from './mediaDropHandover'

const MIME_BY_EXTENSION = {
  mp4: 'video/mp4',
  webm: 'video/webm',
  mov: 'video/quicktime',
  avi: 'video/x-msvideo',
  ogv: 'video/ogg',
}

export default function providerVideoUploader({ label, startTransfer }) {
  return (app) => ({
    mounted() {
      this.pendingRequests = new Map()
      this.activeUploads = new Map()
      this.unanswered = new Map()
      this.queue = []
      this.transferring = false

      this.el.addEventListener('input', (event) => {
        event.preventDefault()

        if (event.target instanceof HTMLInputElement && event.target.files) {
          this.enqueueFiles(Array.from(event.target.files))
          event.target.value = ''
        }
      })

      this._onEnqueueVideos = (event) => {
        this.enqueueFiles(event.detail?.files || [], event.detail?.refs || [], event.detail?.rowKeys || [])
      }
      this.el.addEventListener('brando:enqueue-videos', this._onEnqueueVideos)

      this._onAbortVideo = (event) => this.abortRef(event.detail?.ref)
      this.el.addEventListener('brando:abort-video', this._onAbortVideo)

      this.handleEvent('video_upload_url_ready', (payload) => {
        this.pendingRequests.get(payload.request_ref)?.resolve(payload)
      })

      this.handleEvent('video_upload_url_error', (payload) => {
        console.error('Video upload URL error:', payload)
        this.pendingRequests.get(payload.request_ref)?.resolve(payload)
      })
    },

    // A push made while the connection is down is lost, and so is the answer to
    // one it went down on. The file is with the provider by then.
    reconnected() {
      this.unanswered.forEach((payload) => this.complete(payload))
    },

    destroyed() {
      this.el.removeEventListener('brando:enqueue-videos', this._onEnqueueVideos)
      this.el.removeEventListener('brando:abort-video', this._onAbortVideo)
      const aborted = { status: 'error', error: 'Upload aborted', aborted: true }
      this.queue.forEach(({ requestRef }) => this.announce(requestRef, aborted))
      this.queue = []

      this.pendingRequests.forEach(({ reject }, requestRef) => {
        reject(new Error('Upload aborted'))
        window.BrandoUploads?.externalError?.(requestRef, 'Upload aborted')
        this.announce(requestRef, aborted)
      })
      this.pendingRequests.clear()

      this.activeUploads.forEach((upload, requestRef) => {
        upload.abort()
        window.BrandoUploads?.externalError?.(requestRef, 'Upload aborted')
        this.announce(requestRef, aborted)
      })
      this.activeUploads.clear()
    },

    pushVideoEvent(event, payload, onReply) {
      const target = this.el.dataset.target
      if (target) {
        this.pushEventTo(target, event, payload, onReply)
      } else {
        this.pushEvent(event, payload, onReply)
      }
    },

    // In the video picker, the opening a file was picked in, and what its
    // target showed then, go with the file: a queued one asks for its
    // destination only when its turn comes, maybe from another opening.
    enqueueFiles(files, refs = [], rowKeys = []) {
      const { ref: opening, expectedAssetId: expected } = this.el.dataset

      files.forEach((file, index) => {
        this.queue.push({ file, requestRef: refs[index] || this.requestRef(), opening, expected, rowKey: rowKeys[index] })
      })
      this.pump()
    },

    // Drop a queued file, or abort one already in flight. The owning component
    // has removed its placeholder, so nothing downstream is expecting it.
    abortRef(requestRef) {
      if (!requestRef) return

      this.queue = this.queue.filter((queued) => queued.requestRef !== requestRef)

      const upload = this.activeUploads.get(requestRef)
      if (upload) {
        upload.abort()
        this.activeUploads.delete(requestRef)
        window.BrandoUploads?.externalError?.(requestRef, 'Upload aborted')
      }

      this.pendingRequests.get(requestRef)?.reject(new Error('Upload aborted'))
    },

    pump() {
      if (this.transferring || !this.queue.length) return

      const { file, requestRef, opening, expected, rowKey } = this.queue.shift()
      this.transferring = true

      this.uploadFile(file, requestRef, { opening, expected_asset_id: expected }, rowKey).finally(() => {
        this.transferring = false
        this.pump()
      })
    },

    requestRef() {
      const id = window.crypto?.randomUUID?.() || Math.random().toString(36).slice(2, 14)
      return `video-${id}`
    },

    mimeType(file) {
      if (file.type) return file.type
      const extension = file.name.split('.').pop()?.toLowerCase()
      return MIME_BY_EXTENSION[extension] || 'application/octet-stream'
    },

    waitForUploadUrl(requestRef, timeoutMs = 30000) {
      return new Promise((resolve, reject) => {
        const timer = setTimeout(
          () => reject(new Error('Timed out waiting for upload credentials')),
          timeoutMs
        )

        this.pendingRequests.set(requestRef, {
          resolve: (payload) => {
            clearTimeout(timer)
            resolve(payload)
          },
          reject: (error) => {
            clearTimeout(timer)
            reject(error)
          },
        })
      }).finally(() => this.pendingRequests.delete(requestRef))
    },

    reportProgress(requestRef, videoId, bytesUploaded, bytesTotal) {
      const percentage = Math.round((bytesUploaded / bytesTotal) * 100)

      this.pushVideoEvent('video_upload_progress', {
        request_ref: requestRef,
        video_id: videoId,
        uploaded_mb: (bytesUploaded / 1024 / 1024).toFixed(1),
        total_mb: (bytesTotal / 1024 / 1024).toFixed(1),
        percentage,
      })
      window.BrandoUploads?.externalProgress?.(requestRef, percentage)
      this.announce(requestRef, { status: 'uploading', progress: percentage })
    },

    announce(requestRef, detail) {
      this.el.dispatchEvent(new CustomEvent('brando:video-upload', { detail: { ref: requestRef, ...detail } }))
      settleUpload(requestRef, detail)
    },

    // The server signed `uploadToken` for this request when it created the
    // video; it, not a video id, says which upload finished.
    reportSuccess(requestRef, uploadToken, rowKey) {
      this.activeUploads.delete(requestRef)
      const payload = { request_ref: requestRef, upload_token: uploadToken, ...(rowKey && { row_key: rowKey }) }
      this.unanswered.set(requestRef, payload)
      this.complete(payload)
    },

    // `done` is announced once the server has answered, and its patch shows
    // what the owning component took, with the answer's `error` if it took
    // nothing. The server can be told twice (`reconnected`): the token, the ref
    // and the row say that it is the same upload.
    complete(payload) {
      const requestRef = payload.request_ref

      this.pushVideoEvent('video_upload_complete', payload, (reply) => {
        this.unanswered.delete(requestRef)
        if (reply?.error) {
          window.BrandoUploads?.externalError?.(requestRef, reply.error)
        } else {
          window.BrandoUploads?.externalComplete?.(requestRef)
        }
        this.announce(requestRef, { status: 'done', error: reply?.error })
      })
    },

    reportError(requestRef, file, error) {
      const message = (typeof error === 'string' && error) || error?.message || 'Upload failed'
      this.activeUploads.delete(requestRef)
      this.pushVideoEvent('upload_error', {
        request_ref: requestRef,
        filename: file.name,
        error: message,
      })
      window.BrandoUploads?.externalError?.(requestRef, message)
      this.announce(requestRef, { status: 'error', error: message })
    },

    // Resolves when the transfer settles either way — the queue only cares that
    // this file is done occupying the slot, not whether it succeeded.
    async uploadFile(file, requestRef, origin = {}, rowKey) {
      window.BrandoUploads?.trackExternal?.(file.name, file.size, requestRef)

      try {
        const urlPromise = this.waitForUploadUrl(requestRef)
        this.pushVideoEvent('get_video_upload_url', {
          ...Object.fromEntries(Object.entries(origin).filter(([, value]) => value)),
          request_ref: requestRef,
          filename: file.name,
          size: file.size,
          mime_type: this.mimeType(file),
        })
        const response = await urlPromise

        if (response.error) throw new Error(response.error)

        const videoId = response.video_id

        await new Promise((resolve) => {
          const settle = (fn) => (...args) => {
            fn(...args)
            resolve()
          }

          const upload = startTransfer.call(this, {
            file,
            requestRef,
            response,
            onProgress: (bytesUploaded, bytesTotal) =>
              this.reportProgress(requestRef, videoId, bytesUploaded, bytesTotal),
            onSuccess: settle(() => this.reportSuccess(requestRef, response.upload_token, rowKey)),
            onError: settle((error) => this.reportError(requestRef, file, error)),
          })

          // An aborted transfer reports nothing, and has left its slot
          this.activeUploads.set(requestRef, {
            abort() {
              upload.abort()
              resolve()
            },
          })
        })
      } catch (error) {
        console.error(`${label} upload error:`, error)
        this.activeUploads.get(requestRef)?.abort()
        this.reportError(requestRef, file, error)
      }
    },
  })
}
