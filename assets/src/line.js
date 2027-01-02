// The line to the server. It can go without anybody being told: on a train, or when a
// router hangs. What is sent waits then, for 30 seconds before LiveView gives up on it,
// and up to a minute before the socket does.
//
// So when nothing has been heard for some seconds after something was sent, the page says
// that there is no connection (`brando:line`). The socket is asked itself in between, as a
// server can be slow with one thing and well all the same.
const QUIET_MS = 8000

// When LiveView would load the page anew, the page has from this long to twice that to
// connect again by itself. Not all of them come at once then.
const NEW_PAGE_MS = 5000

let lost = false
let connected = () => true
// Nothing that is sent now gets there
export const lineIsLost = () => lost || !connected()

// A form that has no process to come back to, which its editor can read on (`Form/closed.js`)
const closed = new Set()
export const keepPage = form => closed.add(form)
const isClosed = view => [...closed].some(form => view.el.contains(form))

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

  const say = is => {
    if (is === lost) return
    lost = is
    window.dispatchEvent(new CustomEvent('brando:line'))
  }
  const ask = (ms, unanswered) => {
    clearTimeout(timer)
    timer = setTimeout(unanswered, ms)
    socket.ping(() => {})
  }
  socket.onSent = () => {
    timer ??= setTimeout(() => ask(QUIET_MS / 2, () => say(true)), QUIET_MS / 2)
  }
  const heard = () => {
    clearTimeout(timer)
    timer = null
    say(false)
  }
  socket.onMessage(heard)
  socket.onOpen(heard)

  // The browser knows of a network that goes, and of one that comes: no need to wait for
  // the next try. A connection from before it went can be dead and not know it.
  window.addEventListener('offline', () => say(true))
  window.addEventListener('online', () => {
    if (socket.isConnected()) ask(QUIET_MS / 4, () => socket.breakOff())
    else socket.handleVisibilityChange()
  })

  // LiveView loads the page anew when something it sent had no answer, when it can't join
  // and when the server closes the connection in good order, as one that stops does. What
  // an editor has written goes with the page then, and when nobody answers, the browser's
  // own page stands there, also after the server is back.
  //
  // Here the page connects again, as after any connection that breaks. Phoenix does that by
  // itself but for the unanswered push. It is loaded anew only when it still isn't in, has
  // nothing that would go with it, and there is a server to load it from.
  const load = liveSocket.reloadWithJitter
  let later = null
  liveSocket.reloadWithJitter = function (view, unanswered) {
    if (isClosed(view)) return
    if (unanswered && view.isConnected()) socket.breakOff()
    clearTimeout(later)
    const stays = () => view.isDestroyed() || view.isConnected() || holds() || isClosed(view)
    later = setTimeout(async () => {
      if (!stays() && await answers() && !stays()) load.call(this, view, unanswered)
    }, NEW_PAGE_MS * (1 + Math.random()))
  }
}
