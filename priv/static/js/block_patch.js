/**
 * Brando block patching
 *
 * Patches rendered blocks into a page in place. Shared by the live preview
 * (`livepreview.js`) and frontend edit mode (`frontend_edit.js`), which both
 * receive HTML for single blocks and whole block fields while an editor types.
 *
 * Blocks are delimited by HTML comments the renderer adds with
 * `annotate_blocks: true`: `[+:B<uid>]` … `[-:B<uid>]` around a block,
 * `[+:C<uid>]` … `[-:C<uid>]` around the children inside it. Frontend edit
 * mode also wraps each block field in `[+:F<key>]` … `[-:F<key>]`.
 *
 * Patching needs `morphdom`, loaded with this file.
 */
window.BrandoBlockPatch = (function () {
  // DOM Node Type Constants
  const NODE_TYPES = {
    ELEMENT: 1,
    TEXT: 3,
    COMMENT: 8,
    DOCUMENT: 9,
    DOCUMENT_FRAGMENT: 11
  }

  // Valid node types for lazy loading operations
  const VALID_TARGET_NODES = [NODE_TYPES.ELEMENT, NODE_TYPES.DOCUMENT, NODE_TYPES.DOCUMENT_FRAGMENT]

  /**
   * A document or the window whose members are read past elements named after
   * them; anything else as it is.
   *
   * A document returns an element named after one of its members in place of
   * the member: `<img name="createElement">` makes `document.createElement`
   * that image. By the spec a name or id also hides what the window inherits
   * from `EventTarget`, `addEventListener` among them (Chromium keeps those).
   * Rich text keeps `name` and `id`, so the page's content, and the new HTML of
   * an update, can do either.
   *
   * The result is for reading members only (`in`, `instanceof` and setting a
   * member reach the real object too, but it lists no properties of its own):
   * where a node is expected, pass the document itself.
   * @param {Document|Window|Node} target
   */
  function shield(target) {
    if (proxies.has(target)) return target
    const isWindow = target === window
    if (!isWindow && !(target instanceof Document)) return target

    let shielded = shields.get(target)
    if (!shielded) {
      // The window's named elements sit in its prototype chain, right above
      // `Window.prototype`; a document's are its own properties.
      const prototypes = isWindow ? [Window.prototype, EventTarget.prototype, Object.prototype] : prototypeChain(target)
      // The proxy stands over an empty object of its own, and its traps reach
      // the real one. A proxy must return a non-configurable, non-writable own
      // property of its target as it is, and a site defining a wrapper on the
      // document or window with `Object.defineProperty` makes one: over the
      // real object, the bound function read in its place would throw.
      shielded = new Proxy(Object.create(null), {
        get: (_shell, key) => readMember(target, prototypes, key, isWindow),
        set: (_shell, key, value) => Reflect.set(target, key, value),
        has: (_shell, key) => key in target,
        getPrototypeOf: () => Object.getPrototypeOf(target),
        // Sealed, the empty object would have to report its own prototype
        preventExtensions: () => false
      })
      shields.set(target, shielded)
      proxies.add(shielded)
    }
    return shielded
  }

  const shields = new WeakMap()
  // What `shield` returned: one passed in again is already shielded, and a
  // second proxy would call the first one's getters with it as `this`.
  const proxies = new WeakSet()

  function prototypeChain(target) {
    const chain = []
    for (let proto = Object.getPrototypeOf(target); proto; proto = Object.getPrototypeOf(proto)) chain.push(proto)
    return chain
  }

  // An own property comes first: the window's are its attributes and the
  // page's globals, never a named element; a document's are `location`, and
  // what the site's scripts put there (a `cookie` stand-in in a sandboxed page,
  // livepreview_storage.js, or a patched method), unless an element named after
  // them has taken their place.
  function readMember(target, prototypes, key, isWindow) {
    const own = Object.getOwnPropertyDescriptor(target, key)
    if (own && (isWindow || !isNamedElement(own))) return bindMember(target, own.get ? own.get.call(target) : own.value)

    for (const proto of prototypes) {
      const descriptor = Object.getOwnPropertyDescriptor(proto, key)
      if (descriptor) return bindMember(target, descriptor.get ? descriptor.get.call(target) : descriptor.value)
    }

    // A name no interface defines: the element is what the page has there
    return bindMember(target, Reflect.get(target, key))
  }

  // What a document holds for a name in its content. Its descriptor is a
  // writable data property like any a script sets, so the value tells: the
  // element, an `HTMLCollection` when elements share the name, or the frame's
  // window for an `<iframe>`.
  function isNamedElement(descriptor) {
    const value = descriptor.value
    if (value instanceof Element || value instanceof HTMLCollection) return true
    if (value === null || typeof value !== 'object') return false
    try {
      return value.window === value
    } catch (_) {
      return false
    }
  }

  // Functions are called on the real target: a native method refuses the
  // proxy as `this`, and so does one a site wrapped in a function of its own
  // that passes its `this` on. A bound constructor still works with `new`, but
  // carries none of the constructor's static members: read those from `window`.
  // A document reached through the shield, the window's `document`, is
  // shielded too.
  function bindMember(target, value) {
    if (typeof value === 'function') return value.bind(target)
    return value instanceof Document ? shield(value) : value
  }

  // The page's document, to read members of
  const doc = shield(document)

  /**
   * The uid in a `[+:B<uid>]`-style marker comment.
   * @param {string} value - The comment's text
   */
  function markerUid(value) {
    return value.substring(value.indexOf('<') + 1, value.indexOf('>'))
  }

  /**
   * `target` itself when it matches, then its matching descendants: a block's
   * top-level element can be the lazy image.
   * @param {Node} target
   * @param {string} selector
   * @returns {Element[]}
   */
  function withSelf(target, selector) {
    const found = Array.from(shield(target).querySelectorAll(selector))
    return target.nodeType === NODE_TYPES.ELEMENT && target.matches(selector) ? [target, ...found] : found
  }

  /**
   * Force lazy-loaded images to load immediately
   * @param {Node} target - The DOM node to search within (defaults to document)
   */
  function initializeLazyImages(target = document) {
    // Ensure target is a valid element node
    if (!VALID_TARGET_NODES.includes(shield(target).nodeType)) {
      return
    }

    // Load images with data-ll-image or data-ll-srcset-image attributes
    withSelf(target, '[data-ll-image]:not([data-ll-loaded]), [data-ll-srcset-image]:not([data-ll-loaded])')
      .forEach(lazyImage => {
        if (lazyImage.dataset.src) {
          lazyImage.src = lazyImage.dataset.src
        }
        if (lazyImage.dataset.srcset) {
          lazyImage.srcset = lazyImage.dataset.srcset
        }
        lazyImage.dataset.llLoaded = ''
      })

    // Initialize srcset elements
    withSelf(target, '[data-ll-srcset]:not([data-data-ll-srcset-initialized])')
      .forEach(lazySrcSet => {
        lazySrcSet.dataset.llSrcsetInitialized = ''
      })
  }

  /**
   * Force lazy-loaded videos to load immediately
   * Only processes new videos that haven't been initialized
   * @param {Node} target - The DOM node to search within (defaults to document)
   */
  function initializeLazyVideos(target = document) {
    // Ensure target is a valid element node
    if (!VALID_TARGET_NODES.includes(shield(target).nodeType)) {
      return
    }

    // Initialize video elements that haven't been booted
    withSelf(target, '[data-smart-video] video:not([data-booted])').forEach(videoElement => {
      // Only set src if data-src exists and src is not already set
      if (videoElement.dataset.src && !videoElement.src) {
        videoElement.src = videoElement.dataset.src
      }
      videoElement.dataset.booted = ''
    })

    // Initialize smart video containers
    withSelf(target, '[data-smart-video]:not([data-revealed])').forEach(videoContainer => {
      videoContainer.dataset.revealed = ''
      videoContainer.dataset.booted = ''
      videoContainer.dataset.playing = ''
    })
  }

  function initializeMedia(target) {
    initializeLazyImages(target)
    initializeLazyVideos(target)
  }

  /**
   * Stamp each block's top-level elements with a key morphdom can match on.
   *
   * Blocks are delimited by HTML comments (`[+:B<uid>]` … `[-:B<uid>]`), and
   * comments are invisible to morphdom's matching. With nothing to key on,
   * morphdom pairs `main`'s children up by POSITION, so any structural change —
   * reordering a block, inserting or deleting one above it — makes every element
   * after the change point get rewritten into its neighbour's content. For a
   * video that means the live player is morphed away and a fresh, unbooted
   * container appears in its place: the preview re-initializes a video that never
   * actually changed.
   *
   * Keyed nodes are MOVED instead. morphdom looks the element up by key anywhere
   * in the old tree and relocates it, so a reorder becomes a DOM move and the
   * mounted player survives untouched — as do the `data-smart-video` guards
   * below, which then have a booted player left to protect.
   *
   * Both trees have to be stamped before morphing, or the keys cannot pair up.
   *
   * @param {Node} root - document or parsed document body to stamp
   */
  function stampBlockKeys(root) {
    if (!root || !VALID_TARGET_NODES.includes(shield(root).nodeType)) {
      return
    }

    const iterator = doc.createNodeIterator(root, NodeFilter.SHOW_COMMENT, null, false)
    let curNode

    while ((curNode = iterator.nextNode())) {
      const value = curNode.nodeValue.trim()
      if (!value.startsWith('[+:B')) {
        continue
      }

      const uid = markerUid(value)
      let sibling = curNode.nextSibling
      let index = 0
      let safety = 0

      while (sibling && safety++ < 10000) {
        if (
          sibling.nodeType === NODE_TYPES.COMMENT &&
          sibling.nodeValue.trim().startsWith(`[-:B<${uid}`)
        ) {
          break
        }
        if (sibling.nodeType === NODE_TYPES.ELEMENT) {
          sibling.setAttribute('data-lp-key', `${uid}:${index++}`)
        }
        sibling = sibling.nextSibling
      }
    }
  }

  /**
   * An element the host frontend has taken over: a canvas it draws on, a widget
   * it mounted into. Its script sets attributes and children the server's HTML
   * knows nothing about, and morphing would strip them. The template opts in
   * with `data-lp-preserve="<what it shows>"`; while that value is unchanged,
   * the element and its subtree are left as the frontend made them.
   * @param {Element} fromEl - The element in the page
   * @param {Element} toEl - The element in the new HTML
   * @returns {boolean}
   */
  function isPreserved(fromEl, toEl) {
    return fromEl.hasAttribute('data-lp-preserve') &&
      fromEl.getAttribute('data-lp-preserve') === toEl.getAttribute('data-lp-preserve')
  }

  // How the renderer says a video plays: on its container, which a player
  // mounting there keeps, and on its `<video>` (`Brando.HTML.Video`), which it
  // may replace. The container carries every setting, so a change shows after
  // the site's player has replaced the `<video>` too.
  const PLAYER_ATTRIBUTES = [
    'data-src', 'data-autoplay', 'data-controls', 'data-loop', 'data-muted', 'data-preload', 'data-progress',
  ]
  const VIDEO_ATTRIBUTES = ['autoplay', 'loop', 'muted', 'controls']

  /**
   * A booted video player showing what the new HTML says: the same source,
   * played the same way. It is kept as it is; a changed source or playback
   * setting replaces it. The `<video>` is compared only while it is still the
   * server's.
   * @param {Element} fromEl - The element in the page
   * @param {Element} toEl - The element in the new HTML
   * @returns {boolean}
   */
  function isUnchangedPlayer(fromEl, toEl) {
    if (!fromEl.hasAttribute('data-smart-video') ||
        !(fromEl.hasAttribute('data-booted') || fromEl.hasAttribute('data-view-type')) ||
        PLAYER_ATTRIBUTES.some(name => fromEl.getAttribute(name) !== toEl.getAttribute(name))) {
      return false
    }

    const fromVideo = fromEl.querySelector('video[data-video]')
    const toVideo = toEl.querySelector('video[data-video]')
    return !fromVideo || !toVideo ||
      VIDEO_ATTRIBUTES.every(name => fromVideo.hasAttribute(name) === toVideo.hasAttribute(name))
  }

  /**
   * The server's `<video>` of a player, played differently in the new HTML.
   * @param {Element} fromEl - The element in the page
   * @param {Element} toEl - The element in the new HTML
   * @returns {boolean}
   */
  function isChangedVideo(fromEl, toEl) {
    return fromEl.tagName === 'VIDEO' && fromEl.hasAttribute('data-video') &&
      VIDEO_ATTRIBUTES.some(name => fromEl.hasAttribute(name) !== toEl.hasAttribute(name))
  }

  /**
   * Creates a reusable morphdom configuration
   * @param {boolean} childrenOnly - Whether to only update children
   * @returns {Object} - Morphdom configuration object
   */
  function getMorphdomConfig(childrenOnly = true) {
    return {
      // Falls back to morphdom's own default (`node.id`) so anything already
      // relying on ids keeps working.
      getNodeKey(node) {
        if (node.nodeType !== NODE_TYPES.ELEMENT) {
          return undefined
        }
        return node.getAttribute('data-lp-key') || node.id || undefined
      },

      skipFromChildren(fromEl, toEl) {
        // Preserve a live video player's internals while it shows what the new
        // HTML says (`isUnchangedPlayer`). A container counts as booted if EITHER
        // the live-preview stub (data-booted) OR the host frontend's real player
        // (data-view-type, set by SmartVideo on init) has claimed it. The frontend
        // boots on full load and marks the container with data-view-type — NOT
        // data-booted — so a full-body rerender that only checked data-booted
        // would re-morph the container, tear out the mounted player, and leave a
        // gray box. Checking both markers keeps booted videos intact across
        // rerender while still re-rendering ones whose source or playback
        // settings actually changed.
        if (isUnchangedPlayer(fromEl, toEl)) {
          return true
        }
        // Iframes are opaque — never morph their children. A `<noscript>` is
        // text in the page but parsed elements in the new HTML, so morphing
        // its children would put a live `<video src>` in it, and it would load.
        if (fromEl.tagName === 'IFRAME' || fromEl.tagName === 'NOSCRIPT') {
          return true
        }
        if (isPreserved(fromEl, toEl)) {
          return true
        }
        return false
      },

      onBeforeElUpdated(fromEl, toEl) {
        // Skip update if nodes are identical
        if (fromEl.isEqualNode(toEl)) {
          return false
        }

        // Preserve a live video player ENTIRELY while its source and playback
        // settings are unchanged. The host frontend mounts Vidstack on full load
        // and marks the container with data-view-type (the stub marks it
        // data-booted). Morphing the container at all — even just its
        // attributes — detaches the player and strips the data-view-type marker,
        // leaving a gray box. So an unchanged booted player must be a no-op for
        // both the element and its subtree; a changed one falls through to
        // re-render normally.
        if (isUnchangedPlayer(fromEl, toEl)) {
          return false
        }

        if (isPreserved(fromEl, toEl)) {
          return false
        }

        // Preserve iframes when src hasn't changed (prevents reload flash)
        if (fromEl.tagName === 'IFRAME' && fromEl.getAttribute('src') === toEl.getAttribute('src')) {
          return false
        }

        // Whatever has a `data-src` shows it, as a site's own lazy loader left
        // it in the page. A lazy image `initializeMedia` covers already has it
        // (`prepareMorph`), so an unchanged one compared equal above.
        if (fromEl.dataset.src && toEl.dataset.src) {
          toEl.src = toEl.dataset.src
        }

        // A `<video>` reads autoplay and muted only when it loads, so a video
        // whose playback settings changed is replaced, not updated in place:
        // a playing video would otherwise keep playing with Autoplay off
        if (isChangedVideo(fromEl, toEl)) {
          fromEl.replaceWith(toEl.cloneNode(true))
          return false
        }

        return true
      },
      childrenOnly: childrenOnly,
    }
  }

  /**
   * Make the page and new HTML comparable before morphing one into the other.
   *
   * Stamps block keys in both (see `stampBlockKeys`), and initialises the new
   * HTML's lazy media the way the page's already is. The page's images carry
   * the `src`, `srcset` and `data-ll-loaded` that `initializeMedia` set and the
   * server's HTML never has, so every block with an image compared unequal:
   * morphdom walked into all of them, stripped those attributes, and
   * `initializeMedia` put them back. Initialised alike, an unchanged block is
   * equal and skipped whole. Media in a parsed document does not load.
   *
   * @param {Node} page - The page, or the part of it being morphed
   * @param {Node} incoming - The parsed new HTML
   */
  function prepareMorph(page, incoming) {
    stampBlockKeys(page)
    stampBlockKeys(incoming)
    initializeMedia(incoming)
  }

  // Pre-built morphdom configs to avoid creating new objects on every call
  const MORPHDOM_CONFIG_CHILDREN_ONLY = getMorphdomConfig(true)
  const MORPHDOM_CONFIG_FULL = getMorphdomConfig(false)

  /**
   * Build a map of content blocks for efficient updates.
   * Blocks are identified by HTML comments with UIDs.
   * @param {Node} root - Where to look (defaults to doc.body)
   * @returns {Map} uid → { uid, elements, insertionPoint, start }
   */
  function buildRegistry(root = doc.body) {
    const registry = new Map()
    const iterator = doc.createNodeIterator(root, NodeFilter.SHOW_COMMENT, null, false)

    let curNode
    while ((curNode = iterator.nextNode())) {
      if (curNode.nodeValue.trim().startsWith('[+:B')) {
        const uid = markerUid(curNode.nodeValue)
        const blockElements = []

        // Collect all elements until the closing comment
        let sibling = curNode.nextSibling
        let safety = 0
        while (sibling && safety++ < 10000) {
          if (sibling.nodeType === NODE_TYPES.COMMENT && sibling.nodeValue.trim().startsWith(`[-:B<${uid}`)) {
            registry.set(uid, { uid, elements: blockElements, insertionPoint: sibling, start: curNode })
            break
          } else if (sibling.nodeType === NODE_TYPES.ELEMENT) {
            blockElements.push({ element: sibling, children: [] })
          }
          sibling = sibling.nextSibling
        }
      }
    }

    return registry
  }

  /**
   * Map nested content within block elements
   * @param {Array} blockElements - Array of element objects
   * @param {string} ownerUid - The block whose content slot is being patched
   * @returns {Array} - Elements with their children mapped
   */
  function mapNestedContent(blockElements, ownerUid) {
    return blockElements.map(blockEl => {
      const element = blockEl.element
      const childNodes = []

      const iterator = doc.createNodeIterator(element, NodeFilter.SHOW_COMMENT, null, false)

      let curNode
      while ((curNode = iterator.nextNode())) {
        if (curNode.nodeValue.trim().startsWith('[+:C')) {
          const uid = markerUid(curNode.nodeValue)
          // A multi inside a container has its own slot. Moving its contents
          // a second time would pull them out of the multi.
          if (ownerUid && uid !== ownerUid) continue

          // Collect children until closing comment
          let sibling = curNode.nextSibling
          let safety = 0
          while (sibling && safety++ < 10000) {
            if (sibling.nodeType === NODE_TYPES.COMMENT && sibling.nodeValue.trim() === `[-:C<${uid}>]`) {
              break
            } else {
              // morphdom can reuse the first child's opening comment as the
              // slot's closing comment. Keep the marker text and live elements.
              childNodes.push(sibling.nodeType === NODE_TYPES.ELEMENT ? sibling : sibling.cloneNode())
            }
            sibling = sibling.nextSibling
          }
        }
      }

      blockEl.children = childNodes
      return blockEl
    })
  }

  /**
   * Find the content insertion point within a block
   * @param {Node} blockElement - The block element to search within
   * @returns {Node|null} - The text node marking the insertion point
   */
  function findContentInsertionMarker(blockElement) {
    const iterator = doc.createNodeIterator(blockElement, NodeFilter.SHOW_TEXT, null, false)
    let curNode

    while ((curNode = iterator.nextNode())) {
      if (curNode.nodeValue.trim().startsWith('[$ content $]')) {
        return curNode
      }
    }
    return null
  }

  /**
   * Parse a block's HTML as a fragment, the way it sits in the page.
   *
   * `DOMParser` parses a whole document: a leading `<style>`, `<script>`, `<link>`
   * or `<meta>` is moved into its `<head>`, and table rows outside a table are
   * dropped, so a block starting with any of them lost it on its first edit.
   * A `<template>` keeps them in place.
   * @param {string} html
   * @returns {Element[]} The fragment's top-level elements
   */
  function parseFragment(html) {
    const template = doc.createElement('template')
    template.innerHTML = html
    return Array.from(template.content.childNodes).filter(node => node.nodeType === NODE_TYPES.ELEMENT)
  }

  /**
   * Tell the site's own scripts what the preview just changed.
   *
   * The site's JS initialised the page once, on load. Elements patched in or
   * inserted afterwards — a slider, a lightbox, a canvas whose `data-lp-preserve`
   * value changed — are never initialised again unless the site listens:
   *
   *   document.addEventListener('brando:livepreview:patched', ({ detail }) => {
   *     detail.elements.forEach(el => initWidgets(el))
   *   })
   *
   * `detail.type` is `block` (one block, with its `uid`; no elements when it was
   * removed), `update` (`<main>`), `rerender` (`<body>`) or `field` (a block
   * field in frontend edit mode). `detail.source` is `livepreview` or
   * `frontend-edit`.
   */
  function announcePatch(type, elements, uid, source = 'livepreview') {
    doc.dispatchEvent(
      new CustomEvent('brando:livepreview:patched', { detail: { type, uid, elements, source } })
    )
  }

  /**
   * Patch one block's new HTML into its place in the page.
   *
   * @param {Map} registry - From `buildRegistry`; updated in place
   * @param {Object} payload - `{ uid, rendered_html, has_children }`
   * @returns {Element[]|null} The block's elements after the patch, or null when
   *   the block is not on the page
   */
  function patchBlock(registry, { uid, rendered_html, has_children }) {
    const block = registry.get(uid)

    if (!block) {
      return null
    }

    // Handle empty content (removed blocks)
    if (rendered_html === '') {
      block.elements.forEach(el => el.element.remove())
      block.elements = []
      return []
    }

    // Parse new content. `buildRegistry` only tracks ELEMENT nodes, so the
    // parsed nodes are filtered the same way or the two lists do not line up:
    // index 0 would pair the `[+:B<uid>]` boundary comment against the block's
    // first element, the nodeType check below would fail, and the replace
    // branch would drop the live element without ever running the child
    // splice — which is how a multi-module's children vanished from the preview.
    const newBlocks = parseFragment(rendered_html)

    // Keyed and initialised like the page (`stampBlockKeys`, `prepareMorph`):
    // unkeyed, a block's own nested blocks could not pair with themselves in
    // the page, so morphdom replaced them, players included.
    newBlocks.forEach((newBlock, idx) => {
      newBlock.setAttribute('data-lp-key', `${uid}:${idx}`)
      stampBlockKeys(newBlock)
      initializeMedia(newBlock)
    })

    // The page's elements keyed alike: frontend edit mode never keys the page
    // as a whole, and a keyed node never pairs with an unkeyed one.
    block.elements.forEach(({ element }, idx) => {
      element.setAttribute('data-lp-key', `${uid}:${idx}`)
      stampBlockKeys(element)
    })

    // Update children map if needed
    if (has_children) {
      block.elements = mapNestedContent(block.elements, uid)
    }

    // Handle new blocks (no existing elements)
    if (!block.elements.length) {
      newBlocks.forEach((newBlock, idx) => {
        const newElement = block.insertionPoint.parentNode.insertBefore(newBlock, block.insertionPoint)

        block.elements[idx] = { element: newElement }
        initializeMedia(newElement)
      })
    } else {
      // Update existing blocks
      const newEls = []

      newBlocks.forEach((newBlock, idx) => {
        const existingEl = block.elements[idx]

        if (existingEl && existingEl.element.nodeType === newBlock.nodeType) {
          // Update existing element with morphdom. When the tag changes, morphdom
          // replaces the node and returns the new one; keeping the old reference
          // left the registry pointing at a detached node, so the block's next
          // update went nowhere.
          existingEl.element = morphdom(existingEl.element, newBlock, MORPHDOM_CONFIG_FULL)

          // Handle nested children
          if (has_children && existingEl.children) {
            const childInsertionPoint = findContentInsertionMarker(existingEl.element)
            if (childInsertionPoint) {
              existingEl.children.forEach(child => {
                childInsertionPoint.parentNode.insertBefore(child, childInsertionPoint)
              })
              childInsertionPoint.remove()
            }
          }

          newEls.push(existingEl)
          initializeMedia(existingEl.element)
        } else {
          // Replace element if types don't match
          const newElement = block.insertionPoint.parentNode.insertBefore(newBlock, block.insertionPoint)

          if (existingEl) {
            existingEl.element.remove()
          }

          newEls.push({ element: newElement })
          initializeMedia(newElement)
        }
      })

      // Clean up any extra old elements
      for (let idx = newEls.length; idx < block.elements.length; idx++) {
        if (block.elements[idx]) {
          block.elements[idx].element.remove()
        }
      }

      block.elements = newEls
    }

    // Blocks nested in this one (a root rendered whole) were morphed or
    // replaced along with it: point the registry at what is on the page now.
    block.elements.forEach(({ element }) => {
      buildRegistry(element).forEach((nested, nestedUid) => registry.set(nestedUid, nested))
    })

    return block.elements.map(el => el.element)
  }

  /**
   * The `[+:F<key>]` … `[-:F<key>]` comments around a block field, or null.
   * @param {string} key
   * @param {Node} root
   */
  function findField(key, root = doc.body) {
    const iterator = doc.createNodeIterator(root, NodeFilter.SHOW_COMMENT, null, false)
    let start = null
    let curNode

    while ((curNode = iterator.nextNode())) {
      const value = curNode.nodeValue.trim()
      if (!start && value === `[+:F<${key}>]`) {
        start = curNode
      } else if (start && value === `[-:F<${key}>]`) {
        return { start, end: curNode }
      }
    }

    return null
  }

  /**
   * Replace everything between a field's markers with new HTML.
   *
   * morphdom needs one root to morph, and the field shares its parent with
   * whatever the template put around it. So the parent is copied with the
   * field's nodes swapped for the new ones and morphed into the page, children
   * only: the surrounding nodes are copies of themselves and stay as they are,
   * and keyed block elements are matched and moved, keeping mounted players.
   *
   * @param {string} key - The field key
   * @param {string} html - The field's new HTML, without its own markers
   * @returns {Element|null} The parent that was patched, or null when the field
   *   is not on the page
   */
  function replaceField(key, html) {
    const field = findField(key)
    if (!field || field.start.parentNode !== field.end.parentNode) {
      return null
    }

    const parent = field.start.parentNode
    // Built in a document of its own, where media `prepareMorph` initialises
    // does not load: a copy in the page's document would fetch it.
    const inert = doc.implementation.createHTMLDocument('')
    const next = inert.importNode(parent, false)
    let node = parent.firstChild
    let inField = false

    while (node) {
      if (node === field.start) {
        next.appendChild(inert.importNode(node, false))
        // Parsed by the page's document, which has scripting on like the page:
        // in one without, `<noscript>` content parses as elements.
        const template = doc.createElement('template')
        template.innerHTML = html
        next.appendChild(inert.adoptNode(template.content))
        inField = true
      } else if (node === field.end) {
        next.appendChild(inert.importNode(node, false))
        inField = false
      } else if (!inField) {
        next.appendChild(inert.importNode(node, true))
      }
      node = node.nextSibling
    }

    prepareMorph(parent, next)
    morphdom(parent, next, MORPHDOM_CONFIG_CHILDREN_ONLY)
    initializeMedia(parent)
    return parent
  }

  return {
    NODE_TYPES,
    shield,
    markerUid,
    initializeLazyImages,
    initializeLazyVideos,
    initializeMedia,
    stampBlockKeys,
    prepareMorph,
    isPreserved,
    getMorphdomConfig,
    MORPHDOM_CONFIG_CHILDREN_ONLY,
    MORPHDOM_CONFIG_FULL,
    buildRegistry,
    mapNestedContent,
    findContentInsertionMarker,
    parseFragment,
    announcePatch,
    patchBlock,
    findField,
    replaceField
  }
})()
