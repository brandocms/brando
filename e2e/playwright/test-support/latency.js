// Holds back LiveView frames from the server, in order, so a test can see what
// the page shows before the server has answered. Locally every round trip is a
// few milliseconds, which hides whether an interaction waits for one.
//
//   const latency = await serverLatency(page) // before page.goto
//   latency.set(1500)
//
// Must be installed before the page opens its socket. Frames to the server are
// forwarded untouched.
export async function serverLatency(page) {
  let delay = 0

  await page.routeWebSocket('**/live/websocket*', (socket) => {
    const server = socket.connectToServer()
    // One queue, sent from its head: a frame never overtakes one held before
    // it, when the delay is lowered or when timers fall due together (a timer
    // per frame does not fire in the order the timers were set, and a reply
    // that overtakes its channel's close is dropped).
    const held = []
    const release = () => {
      while (held.length && held[0].at <= Date.now()) {
        const { message } = held.shift()
        if (!page.isClosed()) socket.send(message)
      }
      if (held.length) setTimeout(release, held[0].at - Date.now())
    }

    server.onMessage((message) => {
      held.push({ message, at: Date.now() + delay })
      if (held.length === 1) setTimeout(release, delay)
    })
  })

  return {
    set(ms) {
      delay = ms
    },
  }
}
