import { leavesBehind, letGo } from './Presence/unstored.js'

// The line to the server. It can go without anybody being told: on a train, or when a
// router hangs. What is sent waits then, for 30 seconds before LiveView gives up on it,
// and up to a minute before the socket does.
//
// So when nothing has been heard for some seconds after something was sent, the page says
// that there is no connection (`brando:line`). The socket is asked itself in between, as a
// server can be slow with one thing and well all the same.
const QUIET_MS = 8000

// When LiveView would load the page anew, the page has from this long to twice that to
// connect again by itself. Not all of them come at once then. A page that has been loaded
// so many times and still isn't in has longer.
const NEW_PAGE_MS = 5000
const LOADS_KEY = 'brando:loads'
const LOADS = 10
const LATER_MS = 30000
// A server that is starting, or stopping, can refuse a page once or twice
const REFUSALS = 3

let lost = false
let connected = () => true
// Nothing that is sent now gets there
export const lineIsLost = () => lost || !connected()

// The server answers, and doesn't take the page back: what loads it anew
let over = null
export const pageIsOver = () => over

// A form that has no process to come back to, which its editor can read on (`Form/closed.js`)
const closed = new Set()
export const keepPage = form => closed.add(form)
const isClosed = view => [...closed].some(form => view.el.contains(form))

// Whether the page can go to `to`: at once when no typing is left behind, and otherwise when
// its editor says so. That lets go of it: nobody is asked twice, and no other page asks about
// something that it can't show. Every way out asks here, but for the browser's own.
function mayLeave(to, stays) {
  if (!leavesBehind(to, stays)) return true
  const form = document.querySelector('[data-draft-leave-message]')
  if (form && !window.confirm(form.dataset.draftLeaveMessage)) return false
  letGo()
  return true
}

// Whether the application itself is there: what stands in front of it can answer that it
// isn't. A line that hangs answers nothing.
const answers = async () => {
  try {
    const signal = AbortSignal.timeout(NEW_PAGE_MS)
    const { type, status } = await fetch(window.location.href, { method: 'HEAD', cache: 'no-store', redirect: 'manual', signal })
    return type === 'opaqueredirect' || status < 500
  } catch {
    return false
  }
}

// `holds`: whether the page has something of its editor's that the server hasn't stored
export default function watchLine(liveSocket, holds) {
  const socket = liveSocket.getSocket()
  connected = () => socket.isConnected()
  let timer = null
  let refusals = 0

  const tell = () => window.dispatchEvent(new CustomEvent('brando:line'))
  const say = is => {
    if (is === lost) return
    lost = is
    tell()
  }
  const ask = (ms, unanswered) => {
    clearTimeout(timer)
    timer = setTimeout(unanswered, ms)
    socket.ping(() => {})
  }
  socket.onSent = () => {
    timer ??= setTimeout(() => ask(QUIET_MS / 2, () => say(true)), QUIET_MS / 2)
  }
  const heard = message => {
    clearTimeout(timer)
    timer = null
    if (message?.payload?.response?.rendered && message.topic === liveSocket.main?.channel.topic) cameIn()
    say(false)
  }
  socket.onMessage(heard)
  socket.onOpen(() => {
    refusals = 0
    heard()
  })

  const isOver = anew => {
    const told = !!over === !!anew
    over = anew
    if (!told) tell()
  }
  const cameIn = () => {
    refusals = 0
    isOver(null)
    liveSocket.sessionStorage.removeItem(LOADS_KEY)
    joinSticky()
  }
  // LiveView gives up what is beside the page, as the upload manager, after three refusals,
  // which can come after the page is in
  let missing = null
  const joinSticky = (ms = NEW_PAGE_MS) => {
    clearTimeout(missing)
    const sticky = Object.values(liveSocket.roots).filter(({ el }) => el.isConnected && el.hasAttribute('data-phx-sticky'))
    for (const view of sticky.filter(view => view.isDestroyed())) {
      delete liveSocket.roots[view.id]
      liveSocket.newRootView(view.el).join()
    }
    if (sticky.some(view => !view.isConnected())) missing = setTimeout(joinSticky, ms, ms * 2)
  }

  // The browser knows of a network that goes, and of one that comes: no need to wait for
  // the next try. A connection from before it went can be dead and not know it.
  window.addEventListener('offline', () => say(true))
  window.addEventListener('online', () => {
    if (socket.isConnected()) ask(QUIET_MS / 2, () => socket.breakOff())
    else socket.online()
  })

  // While the page holds something, nothing takes it away without asking: not LiveView, when
  // something it sent had no answer, when it can't join or when a server that stops closes
  // the connection, and no redirect, as of one whose login has ended. When nobody answers,
  // the browser's own page would stand there, also after the server is back.
  //
  // So the page connects again, as after any connection that breaks. Phoenix does that by
  // itself but for the unanswered push. It is loaded anew only when it still isn't in, holds
  // nothing, and there is a server to load it from. Where that won't have it back, it says so.
  const load = () => {
    if (liveSocket.pendingLink) window.location.href = liveSocket.pendingLink
    else window.location.reload()
  }
  let later = null
  liveSocket.reloadWithJitter = function (view, unanswered) {
    if (isClosed(view)) return
    if (unanswered && view.isConnected()) socket.breakOff()
    if (!unanswered && socket.isConnected() && ++refusals >= REFUSALS && holds()) isOver(load)
    clearTimeout(later)
    const stays = () => view.isDestroyed() || view.isConnected() || holds() || isClosed(view)
    const loads = Number(this.sessionStorage.getItem(LOADS_KEY)) || 0
    later = setTimeout(async () => {
      if (stays() || !await answers() || stays()) return
      this.sessionStorage.setItem(LOADS_KEY, loads + 1)
      load()
    }, (loads < LOADS ? NEW_PAGE_MS : LATER_MS) * (1 + Math.random()))
  }

  // LiveView asks before a link, and before Back and Forward, which it then puts back
  window.addEventListener('phx:before-navigate', event => {
    const { href, patch, pop } = event.detail
    const { main } = liveSocket
    const stays = patch && main?.isConnected() && (!pop || window.history.state?.id === main.id)
    if (!mayLeave(href, stays)) event.preventDefault()
  })
  // What the server answers by leading the page away, as another content language
  window.addEventListener('click', event => {
    if (!event.target.closest('[data-leaves-form]') || mayLeave()) return
    event.preventDefault()
    event.stopImmediatePropagation()
  }, true)

  // The server sends the page elsewhere. One that it won't have back says so, and can be
  // read. One that is in asks, and stays by connecting again: its process is gone by then.
  const sent = (to, left, go) => {
    const { main } = liveSocket
    if (left && (!main.isConnected() || main.isJoinPending())) isOver(() => { if (mayLeave(to)) go() })
    else if (mayLeave(to)) go()
    else socket.breakOff()
  }
  const { redirect, historyRedirect, unload } = liveSocket
  liveSocket.redirect = function (...to) { sent(to[0], holds(), () => redirect.apply(this, to)) }
  liveSocket.historyRedirect = function (...to) {
    const [event, href] = to
    const go = () => historyRedirect.apply(this, to)
    if (event.type === 'phx:server-navigate') sent(href, leavesBehind(href), go)
    else if (mayLeave(href)) go()
  }
  // Where the browser asks, the page is still there for one who stays
  liveSocket.unload = function () { if (!holds()) unload.call(this) }
  window.addEventListener('beforeunload', event => {
    if (!holds()) return
    event.preventDefault()
    event.returnValue = ''
  })
}
