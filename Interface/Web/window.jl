# What a script sees of a browser: `window`, `document`, the elements, events
# and timers. It's written in JavaScript, since most of it is what JavaScript
# says of an object: its class, its getters, what `instanceof` gives.
#
# script.jl runs `WINDOW` once in each page's context. It's one function, which
# takes `native`: the Julia functions of script.jl that read and change the
# page's tree. A node is a number there. Here, `wrap(number)` gives the object
# that a script holds for it, and always the same object for the same node.
#
# The function gives back what Julia calls later: `tick` runs the timers that
# are due, `click` and `fire` send an event, `ready` says that the page is
# read, `script` says which <script> is running, `rejected` logs a promise
# that failed with no script to take it, and `alive` lists the nodes that some
# script still holds.
#
# An object lives for as long as its node is in a tree that a script can reach:
# each object keeps the objects of its node's children. So what a script puts
# on an element (a listener, a property of its own) is there when the script
# finds the element again.

const WINDOW = raw"""
(function (native, initial) {
'use strict'

const ID = Symbol('id'), LISTENERS = Symbol('listeners'), HANDLERS = Symbol('handlers')
const STOP = Symbol('stop'), PATH = Symbol('path'), NOTE = Symbol('note')
const TAG = Symbol('tag'), TAG_UPPER = Symbol('tagUpper'), ATTRS = Symbol('attrs'), DATA = Symbol('data')
const PARENT = Symbol('parent'), FIRST = Symbol('first'), LAST = Symbol('last'), PREV = Symbol('prev'), NEXT = Symbol('next')
const CONNECTED = Symbol('connected'), CONTENT = Symbol('content'), IN_SHADOW = Symbol('inShadow')
const STYLE_MAP = Symbol('styleMap'), STYLE_RAW = Symbol('styleRaw'), STYLE_DIRTY = Symbol('styleDirty'), STYLE_LAYOUT = Symbol('styleLayout')
const ROOT = native.root()
const QUIRKS = native.quirks()
const global = globalThis
const wrappers = new Map()      // the object of each node that a script has met, by the node's number
const idMap = new Map()         // connected element(s) by id attribute for O(1) getElementById
const classes = Object.create(null)   // the class of the objects of each tag
const observers = new Set()     // the MutationObservers that watch something
// The elements that the page defines with customElements.define: each name's class and the attributes that it watches
const defined = new Map(), NAMES = new Map()
const MADE = Symbol('made'), INSIDE = Symbol('inside'), SHADOW = Symbol('shadow')
let upgrading = null            // the element that a defined class is being made for, while it's made
let document = null
let rootEl = null
let nextId = 0                  // JS-created nodes get negative IDs (-1, -2, ...)

// --- batched mutation buffer (JS -> Julia) ------------------------------------------------
const OP_CREATE_EL = 1, OP_CREATE_TEXT = 2, OP_CREATE_COMMENT = 3, OP_CREATE_FRAG = 4
const OP_INSERT = 5, OP_REMOVE = 6, OP_SET_ATTR = 7, OP_REMOVE_ATTR = 8
const OP_SET_DATA = 9, OP_SET_TEXT = 10, OP_SET_CONTENT = 11

let ops = new Int32Array(2048)
let opLen = 0
const strs = []
const dirtyStyles = new Set()
let domVersion = 0

function ensureOps(need) {
  if (opLen + need <= ops.length) return
  let cap = ops.length
  while (cap < opLen + need) cap *= 2
  const next = new Int32Array(cap)
  next.set(ops.subarray(0, opLen))
  ops = next
}
function emit1(op, a) { ensureOps(2); ops[opLen++] = op; ops[opLen++] = a; domVersion++ }
function emit2(op, a, b) { ensureOps(3); ops[opLen++] = op; ops[opLen++] = a; ops[opLen++] = b; domVersion++ }
function emit3(op, a, b, c) { ensureOps(4); ops[opLen++] = op; ops[opLen++] = a; ops[opLen++] = b; ops[opLen++] = c; domVersion++ }
function emit1s(op, a, s) { ensureOps(2); ops[opLen++] = op; ops[opLen++] = a; strs.push(s); domVersion++ }
function emit1s2(op, a, s1, s2) { ensureOps(2); ops[opLen++] = op; ops[opLen++] = a; strs.push(s1, s2); domVersion++ }
function emit1s2Quiet(op, a, s1, s2) { ensureOps(2); ops[opLen++] = op; ops[opLen++] = a; strs.push(s1, s2) }
function emit2s(op, a, b, s) { ensureOps(3); ops[opLen++] = op; ops[opLen++] = a; ops[opLen++] = b; strs.push(s); domVersion++ }

function syncStyle(el) {
  if (!el[STYLE_DIRTY]) return
  const layoutDirty = !!el[STYLE_LAYOUT]
  el[STYLE_DIRTY] = false
  el[STYLE_LAYOUT] = false
  dirtyStyles.delete(el)
  const found = el[STYLE_MAP]
  let text = ''
  if (found && found.size) {
    const parts = []
    for (const [k, v] of found) parts.push(`${k}: ${v[0]}${v[1] ? ' !important' : ''}`)
    text = parts.join('; ') + ';'
  }
  el[STYLE_RAW] = text
  if (text) {
    el[ATTRS].set('style', text)
    layoutDirty ? emit1s2(OP_SET_ATTR, el[ID], 'style', text) : emit1s2Quiet(OP_SET_ATTR, el[ID], 'style', text)
  } else {
    if (el[ATTRS].delete('style')) emit1s(OP_REMOVE_ATTR, el[ID], 'style')
  }
}

const flushHooks = []
function flush() {
  if (dirtyStyles.size) {
    for (const el of dirtyStyles) syncStyle(el)
  }
  if (opLen) {
    const n = opLen
    opLen = 0
    native.flush(ops, n, strs)
    strs.length = 0
  }
  for (let i = 0; i < flushHooks.length; i++) flushHooks[i]()
}
global[Symbol.for('ladder.flush')] = flush
global[Symbol.for('ladder.onflush')] = fn => flushHooks.push(fn)

const microtask = typeof global.queueMicrotask === 'function' ? global.queueMicrotask.bind(global) : f => { Promise.resolve().then(f) }

function report(e) {
  let text
  try { text = e instanceof Error ? (e.stack ? `${e.name}: ${e.message}\n${e.stack}` : `${e.name}: ${e.message}`) : 'Uncaught ' + String(e) }
  catch (_) { text = 'Uncaught error' }
  native.log('error', text)
}

class DOMException extends Error {
  constructor(message = '', name = 'Error') { super(message); this.name = name }
}
const wrong = (name, message) => new DOMException(message, name)

// --- events -------------------------------------------------------------------------------

class Event {
  constructor(type, init = {}) {
    this.type = String(type)
    this.bubbles = !!init.bubbles
    this.cancelable = !!init.cancelable
    this.composed = !!init.composed
    this.defaultPrevented = false
    this.target = null
    this.currentTarget = null
    this.eventPhase = 0
    this.isTrusted = false
    this.timeStamp = native.now()
    this[STOP] = 0
  }
  preventDefault() { if (this.cancelable) this.defaultPrevented = true }
  stopPropagation() { this[STOP] |= 1 }
  stopImmediatePropagation() { this[STOP] |= 3 }
  composedPath() { return this[PATH] ? [...this[PATH]] : [] }
  initEvent(type, bubbles = false, cancelable = false) { this.type = String(type); this.bubbles = !!bubbles; this.cancelable = !!cancelable }
  get srcElement() { return this.target }
  get returnValue() { return !this.defaultPrevented }
  set returnValue(v) { if (v === false) this.preventDefault() }
  get cancelBubble() { return (this[STOP] & 1) !== 0 }
  set cancelBubble(v) { if (v) this.stopPropagation() }
}
Object.assign(Event, {NONE: 0, CAPTURING_PHASE: 1, AT_TARGET: 2, BUBBLING_PHASE: 3})

class CustomEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.detail = init.detail ?? null }
  initCustomEvent(type, bubbles, cancelable, detail) { this.initEvent(type, bubbles, cancelable); this.detail = detail ?? null }
}
class UIEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.view = init.view ?? global; this.detail = init.detail ?? 0 }
}
class MouseEvent extends UIEvent {
  constructor(type, init = {}) {
    super(type, init)
    for (const k of ['clientX', 'clientY', 'screenX', 'screenY', 'button', 'buttons', 'movementX', 'movementY']) this[k] = Number(init[k] ?? 0)
    for (const k of ['altKey', 'ctrlKey', 'metaKey', 'shiftKey']) this[k] = !!init[k]
    this.relatedTarget = init.relatedTarget ?? null
  }
  get pageX() { return this.clientX }
  get pageY() { return this.clientY + native.scroll() }
  get x() { return this.clientX }
  get y() { return this.clientY }
  get offsetX() { return this.target instanceof Element ? this.clientX - this.target.getBoundingClientRect().left : this.clientX }
  get offsetY() { return this.target instanceof Element ? this.clientY - this.target.getBoundingClientRect().top : this.clientY }
  getModifierState() { return false }
}
class PointerEvent extends MouseEvent {
  constructor(type, init = {}) {
    super(type, init)
    this.pointerId = init.pointerId ?? 1
    this.width = Number(init.width ?? 1)
    this.height = Number(init.height ?? 1)
    this.pressure = Number(init.pressure ?? (this.buttons ? 0.5 : 0))
    this.tangentialPressure = Number(init.tangentialPressure ?? 0)
    this.tiltX = Number(init.tiltX ?? 0)
    this.tiltY = Number(init.tiltY ?? 0)
    this.twist = Number(init.twist ?? 0)
    this.pointerType = String(init.pointerType ?? 'mouse')
    this.isPrimary = init.isPrimary ?? true
  }
  getCoalescedEvents() { return [] }
  getPredictedEvents() { return [] }
}
class WheelEvent extends MouseEvent {
  constructor(type, init = {}) { super(type, init); for (const k of ['deltaX', 'deltaY', 'deltaZ', 'deltaMode']) this[k] = Number(init[k] ?? 0) }
}
Object.assign(WheelEvent, {DOM_DELTA_PIXEL: 0, DOM_DELTA_LINE: 1, DOM_DELTA_PAGE: 2})
class KeyboardEvent extends UIEvent {
  constructor(type, init = {}) {
    super(type, init)
    this.key = String(init.key ?? '')
    this.code = String(init.code ?? '')
    this.repeat = !!init.repeat
    this.keyCode = this.which = Number(init.keyCode ?? 0)
    for (const k of ['altKey', 'ctrlKey', 'metaKey', 'shiftKey']) this[k] = !!init[k]
  }
  getModifierState() { return false }
}
class FocusEvent extends UIEvent {
  constructor(type, init = {}) { super(type, init); this.relatedTarget = init.relatedTarget ?? null }
}
class InputEvent extends UIEvent {
  constructor(type, init = {}) { super(type, init); this.data = init.data ?? null; this.inputType = init.inputType ?? '' }
}
class ErrorEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.message = init.message ?? ''; this.error = init.error ?? null; this.filename = init.filename ?? ''; this.lineno = init.lineno ?? 0; this.colno = init.colno ?? 0 }
}
class MessageEvent extends Event {
  constructor(type, init = {}) {
    super(type, init)
    this.data = init.data ?? null
    this.origin = String(init.origin ?? '')
    this.lastEventId = String(init.lastEventId ?? '')
    this.source = init.source ?? null
    this.ports = init.ports ? [...init.ports] : []
  }
}
class PopStateEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.state = init.state ?? null }
}
class HashChangeEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.oldURL = String(init.oldURL ?? ''); this.newURL = String(init.newURL ?? '') }
}
class PageTransitionEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.persisted = !!init.persisted }
}
class StorageEvent extends Event {
  constructor(type, init = {}) {
    super(type, init)
    this.key = init.key ?? null; this.oldValue = init.oldValue ?? null; this.newValue = init.newValue ?? null
    this.url = String(init.url ?? ''); this.storageArea = init.storageArea ?? null
  }
}
class PromiseRejectionEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.promise = init.promise ?? null; this.reason = init.reason }
}
class TransitionEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.propertyName = String(init.propertyName ?? ''); this.elapsedTime = Number(init.elapsedTime) || 0; this.pseudoElement = String(init.pseudoElement ?? '') }
}
class AnimationEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.animationName = String(init.animationName ?? ''); this.elapsedTime = Number(init.elapsedTime) || 0; this.pseudoElement = String(init.pseudoElement ?? '') }
}
class ClipboardEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.clipboardData = init.clipboardData ?? null }
}
class DragEvent extends MouseEvent {
  constructor(type, init = {}) { super(type, init); this.dataTransfer = init.dataTransfer ?? null }
}
class SubmitEvent extends Event {
  constructor(type, init = {}) { super(type, init); this.submitter = init.submitter ?? null }
}
class ProgressEvent extends Event {
  constructor(type, init = {}) {
    super(type, init)
    this.lengthComputable = !!init.lengthComputable
    this.loaded = Number(init.loaded) || 0
    this.total = Number(init.total) || 0
  }
}

// The names that a handler can have as a property (`el.onclick = f`) or in a tag (`<a onclick="...">`)
const HANDLED = ['abort', 'blur', 'canplay', 'canplaythrough', 'change', 'click', 'contextmenu', 'dblclick', 'durationchange', 'emptied', 'ended',
  'error', 'focus', 'focusin', 'focusout', 'input', 'keydown', 'keypress', 'keyup', 'load', 'loadeddata', 'loadedmetadata', 'loadstart',
  'mousedown', 'mouseenter', 'mouseleave', 'mousemove', 'mouseout', 'mouseover', 'mouseup', 'pause', 'play', 'playing',
  'pointerdown', 'pointermove', 'pointerup', 'pointerover', 'pointerout', 'pointerenter', 'pointerleave', 'pointercancel',
  'gotpointercapture', 'lostpointercapture', 'progress', 'ratechange', 'readystatechange', 'reset', 'resize', 'scroll', 'seeked', 'seeking',
  'select', 'stalled', 'submit', 'suspend', 'timeupdate', 'toggle', 'touchend', 'touchmove', 'touchstart', 'transitionend', 'animationend',
  'volumechange', 'waiting', 'wheel', 'DOMContentLoaded', 'hashchange', 'popstate', 'unload', 'beforeunload', 'message', 'visibilitychange',
  'pointerlockchange', 'pointerlockerror']

class EventTarget {
  static [Symbol.hasInstance](x) {
    return (this === EventTarget && x === global) || (this.prototype != null && Object.prototype.isPrototypeOf.call(this.prototype, x))
  }
  addEventListener(type, listener, options) {
    if (listener == null) return
    const capture = typeof options === 'boolean' ? options : !!(options && options.capture)
    const once = !!(options && options.once)
    const all = this[LISTENERS] || (this[LISTENERS] = new Map())
    type = String(type)
    let list = all.get(type)
    if (!list) all.set(type, list = [])
    if (list.some(l => l.listener === listener && l.capture === capture)) return
    list.push({listener, capture, once})
    const signal = options && options.signal
    if (signal) signal.addEventListener('abort', () => this.removeEventListener(type, listener, capture), {once: true})
  }
  removeEventListener(type, listener, options) {
    const capture = typeof options === 'boolean' ? options : !!(options && options.capture)
    const list = this[LISTENERS] && this[LISTENERS].get(String(type))
    if (!list) return
    const i = list.findIndex(l => l.listener === listener && l.capture === capture)
    if (i >= 0) { list[i].removed = true; list.splice(i, 1) }
  }
  dispatchEvent(event) {
    if (!(event instanceof Event)) throw new TypeError('Argument 1 of dispatchEvent must be an Event')
    return dispatch(this, event)
  }
}

// The handler that `on<type>` names for `target`: a function that a script set, or the code in the element's tag
function handler(target, type) {
  const set = target[HANDLERS]
  if (set && type in set) return set[type]
  if (!(target instanceof Element)) return null
  const code = target[ATTRS].get('on' + type.toLowerCase())
  if (code == null) return null
  let made = null
  try { made = new Function('event', code) } catch (e) { report(e) }
  ;(target[HANDLERS] || (target[HANDLERS] = {}))[type] = made
  return made
}

function handlers(proto, types = HANDLED) {
  // JavaScriptCore passes `undefined` as `this` to strict accessors on `globalThis` when accessed as bare identifiers (e.g. `onresize = f`)
  const fallback = proto === global ? global : null
  for (const type of types) {
    Object.defineProperty(proto, 'on' + type.toLowerCase(), {
      configurable: true, enumerable: true,
      get() { return handler(this ?? fallback, type) },
      set(f) {
        const target = this ?? fallback
        ;(target[HANDLERS] || (target[HANDLERS] = {}))[type] = typeof f === 'function' ? f : null
      },
    })
  }
}

// What an event goes to after `target`: the node above it, then the document, then the window
function above(target, event) {
  if (target === global) return null
  if (target instanceof Document) return event.type === 'load' ? null : global
  if (target instanceof Node) return target.parentNode
  return null
}

// Call what listens on `target` for the event. On the way down (phase 1) that's the listeners that asked for the way down, and on
// the way up (phase 3) the others. On the element itself (phase 2) it's both, the ones for the way down first.
function invoke(target, event, phase) {
  event.currentTarget = target
  event.eventPhase = phase
  const list = target[LISTENERS] && target[LISTENERS].get(event.type)
  const call = capture => {
    if (!list) return
    for (const l of [...list]) {
      if (l.removed || l.capture !== capture) continue
      if (l.once) target.removeEventListener(event.type, l.listener, l.capture)
      try {
        if (typeof l.listener === 'function') l.listener.call(target, event)
        else if (l.listener && typeof l.listener.handleEvent === 'function') l.listener.handleEvent(event)
      } catch (e) { report(e) }
      if (event[STOP] & 2) return
    }
  }
  if (phase !== 3) call(true)
  if (phase === 1 || event[STOP] & 2) return
  const f = handler(target, event.type)
  if (f) {
    try { if (f.call(target, event) === false) event.preventDefault() } catch (e) { report(e) }
  }
  if (!(event[STOP] & 2)) call(false)
}

function dispatch(target, event) {
  event.target = target
  event[STOP] = 0
  const path = []
  for (let t = target; t; t = above(t, event)) path.push(t)
  event[PATH] = path
  for (let i = path.length - 1; i >= 1 && !(event[STOP] & 1); i--) invoke(path[i], event, 1)
  if (!(event[STOP] & 1)) invoke(target, event, 2)
  if (event.bubbles) for (let i = 1; i < path.length && !(event[STOP] & 1); i++) invoke(path[i], event, 3)
  event.currentTarget = null
  event.eventPhase = 0
  return !event.defaultPrevented
}

// --- the object of a node (JS-owned DOM tree + batched flush to Julia) --------------------

function addId(id, el) {
  if (!id) return
  const cur = idMap.get(id)
  if (!cur) idMap.set(id, el)
  else if (cur instanceof Set) cur.add(el)
  else if (cur !== el) idMap.set(id, new Set([cur, el]))
}
function removeId(id, el) {
  if (!id) return
  const cur = idMap.get(id)
  if (cur === el) idMap.delete(id)
  else if (cur instanceof Set) {
    cur.delete(el)
    if (cur.size === 0) idMap.delete(id)
    else if (cur.size === 1) idMap.set(id, cur.values().next().value)
  }
}
function setConnected(n, conn, inSh = false) {
  const sh = inSh || n instanceof ShadowRoot
  if (n[CONNECTED] === conn && !!n[IN_SHADOW] === sh) return
  n[CONNECTED] = conn
  n[IN_SHADOW] = sh
  if (n.nodeType === 1 && !sh) {
    const id = n[ATTRS].get('id')
    if (id) conn ? addId(id, n) : removeId(id, n)
  }
  if (n[SHADOW]) setConnected(n[SHADOW], conn, true)
  for (let c = n[FIRST]; c; c = c[NEXT]) setConnected(c, conn, sh)
}

function initNode(w, id, kind, tag, data) {
  w[ID] = id
  w[PARENT] = null
  w[FIRST] = null
  w[LAST] = null
  w[PREV] = null
  w[NEXT] = null
  w[CONNECTED] = false
  if (kind === 1) {
    w[TAG] = tag
    w[TAG_UPPER] = tag.toUpperCase()
    w[ATTRS] = new Map()
  } else if (kind === 3 || kind === 8) {
    w[DATA] = data
  }
  wrappers.set(id, new WeakRef(w))
  return w
}

function makeNode(kind, tag, data, doUpgrade = true) {
  const id = --nextId
  const C = kind === 1 ? classes[tag] || HTMLElement : kind === 3 ? Text : kind === 8 ? Comment : DocumentFragment
  const w = initNode(Object.create(C.prototype), id, kind, tag, data)
  if (kind === 1) {
    emit1s(OP_CREATE_EL, id, tag)
    if (doUpgrade && defined.has(tag)) upgrade(w)
  } else if (kind === 3) {
    emit1s(OP_CREATE_TEXT, id, data)
  } else if (kind === 8) {
    emit1s(OP_CREATE_COMMENT, id, data)
  } else {
    emit1(OP_CREATE_FRAG, id)
  }
  return w
}

function link(parent, child, before) {
  child[PARENT] = parent
  if (!before) {
    const last = parent[LAST]
    child[PREV] = last
    child[NEXT] = null
    if (last) last[NEXT] = child
    else parent[FIRST] = child
    parent[LAST] = child
  } else {
    const prev = before[PREV]
    child[PREV] = prev
    child[NEXT] = before
    before[PREV] = child
    if (prev) prev[NEXT] = child
    else parent[FIRST] = child
  }
  if (parent[CONNECTED]) setConnected(child, true, !!parent[IN_SHADOW] || parent instanceof ShadowRoot)
}

function unlink(child) {
  const parent = child[PARENT]
  if (!parent) return
  const prev = child[PREV], next = child[NEXT]
  if (prev) prev[NEXT] = next
  else parent[FIRST] = next
  if (next) next[PREV] = prev
  else parent[LAST] = prev
  child[PARENT] = null
  child[PREV] = null
  child[NEXT] = null
  if (child[CONNECTED]) setConnected(child, false, !!child[IN_SHADOW])
}

function clearChildrenJS(parent) {
  for (let c = parent[FIRST]; c; ) {
    const next = c[NEXT]
    c[PARENT] = null
    c[PREV] = null
    c[NEXT] = null
    if (c[CONNECTED]) setConnected(c, false)
    c = next
  }
  parent[FIRST] = null
  parent[LAST] = null
}

// Hydrate a `[nums, strs]` snapshot from Julia into JS node wrappers.
// If `attachTo` is provided, top-level nodes (parentId === 0) are linked as children of `attachTo`.
function hydrate(nums, strs, attachTo = null) {
  let ni = 0, si = 0
  let first = null
  const pendingTemplates = []
  const byId = new Map()
  while (ni < nums.length) {
    const id = nums[ni++], kind = nums[ni++], pid = nums[ni++]
    let w
    if (kind === 1) {
      const nattrs = nums[ni++], cid = nums[ni++]
      const tag = strs[si++]
      const C = classes[tag] || HTMLElement
      w = initNode(Object.create(C.prototype), id, 1, tag, '')
      for (let k = 0; k < nattrs; k++) w[ATTRS].set(strs[si++], strs[si++])
      if (cid) pendingTemplates.push([w, cid])
    } else if (kind === 3) {
      w = initNode(Object.create(Text.prototype), id, 3, '', strs[si++])
    } else if (kind === 8) {
      w = initNode(Object.create(Comment.prototype), id, 8, '', strs[si++])
    } else {
      w = initNode(Object.create(DocumentFragment.prototype), id, 11, '', '')
    }
    byId.set(id, w)
    if (!first) first = w
    if (pid) {
      const p = byId.get(pid) || wrap(pid)
      if (p) link(p, w, null)
    } else if (attachTo) {
      // Do not attach a <template>'s detached content fragment to `attachTo`
      let isTemplateContent = false
      for (let t = 0; t < pendingTemplates.length; t++) {
        if (pendingTemplates[t][1] === id) { isTemplateContent = true; break }
      }
      if (!isTemplateContent) link(attachTo, w, null)
    }
  }
  for (const [tpl, cid] of pendingTemplates) tpl[CONTENT] = byId.get(cid) || wrap(cid)
  if (defined.size) {
    for (const w of byId.values()) if (w.nodeType === 1 && defined.has(w[TAG])) upgrade(w)
  }
  return first
}

function wrap(id) {
  if (!id) return null
  const ref = wrappers.get(id)
  return ref ? ref.deref() ?? null : null
}

function collectText(n) {
  let out = ''
  for (let c = n[FIRST]; c; c = c[NEXT]) {
    if (c.nodeType === 3) out += c[DATA]
    else if (c.nodeType === 1 || c.nodeType === 11) out += collectText(c)
  }
  return out
}

function cloneNodeJS(n, deep) {
  let copy
  if (n.nodeType === 3) {
    copy = makeNode(3, '', n[DATA])
  } else if (n.nodeType === 8) {
    copy = makeNode(8, '', n[DATA])
  } else if (n.nodeType === 11) {
    copy = makeNode(11, '', '')
  } else {
    copy = makeNode(1, n[TAG], '', false)
    syncStyle(n)
    for (const [k, v] of n[ATTRS]) {
      copy[ATTRS].set(k, v)
      emit1s2(OP_SET_ATTR, copy[ID], k, v)
    }
    if (defined.has(n[TAG])) upgrade(copy)
    if (deep && n[CONTENT]) {
      const fc = cloneNodeJS(n[CONTENT], true)
      copy[CONTENT] = fc
      emit2(OP_SET_CONTENT, copy[ID], fc[ID])
    }
  }
  if (deep) {
    for (let c = n[FIRST]; c; c = c[NEXT]) {
      const k = cloneNodeJS(c, true)
      link(copy, k, null)
      emit3(OP_INSERT, copy[ID], k[ID], 0)
    }
  }
  return copy
}

function treeOrder(a, b) {
  const ta = [], tb = []
  let ra = a, rb = b
  while (ra[PARENT] && ra[PARENT] !== document) {
    let idx = 0
    for (let p = ra[PREV]; p; p = p[PREV]) idx++
    ta.push(idx)
    ra = ra[PARENT]
  }
  while (rb[PARENT] && rb[PARENT] !== document) {
    let idx = 0
    for (let p = rb[PREV]; p; p = p[PREV]) idx++
    tb.push(idx)
    rb = rb[PARENT]
  }
  if (ra !== rb) return 0
  let i = ta.length - 1, j = tb.length - 1
  while (i >= 0 && j >= 0) {
    if (ta[i] !== tb[j]) return ta[i] < tb[j] ? -1 : 1
    i--; j--
  }
  return ta.length - tb.length
}

function collectByTag(root, tag, self, out) {
  if (self && root.nodeType === 1 && (tag === '*' || root[TAG] === tag)) out.push(root)
  for (let c = root[FIRST]; c; c = c[NEXT]) {
    if (c.nodeType !== 1) continue
    if (tag === '*' || c[TAG] === tag) out.push(c)
    if (c[FIRST]) collectByTag(c, tag, false, out)
  }
  return out
}

function collectByClass(root, words, out) {
  for (let c = root[FIRST]; c; c = c[NEXT]) {
    if (c.nodeType !== 1) continue
    const cls = c[ATTRS].get('class')
    if (cls) {
      const tokens = cls.split(/\s+/)
      let ok = true
      for (let i = 0; i < words.length; i++) if (!tokens.includes(words[i])) { ok = false; break }
      if (ok) out.push(c)
    }
    if (c[FIRST]) collectByClass(c, words, out)
  }
  return out
}

class NodeList extends Array {
  static get [Symbol.species]() { return Array }
  item(i) { return this[i] ?? null }
  namedItem(name) { return this.find(e => e.id === name || (e.getAttribute && e.getAttribute('name') === name)) ?? null }
}
const HTMLCollection = NodeList
const list = ids => {
  const out = new NodeList()
  for (let i = 0; i < ids.length; i++) { const w = wrap(ids[i]); if (w) out.push(w) }
  return out
}
const scope = n => n instanceof Document ? 0 : n[ID]
const node = x => x instanceof Node ? x : document.createTextNode(String(x))

// What scripts that watch the page are told of a change
function record(target, type, details) {
  for (const o of observers) o[NOTE](target, type, details)
}

function place(parent, child, before) {
  if (!(child instanceof Node)) throw new TypeError('The node to add is not a Node')
  if (parent instanceof Document || child instanceof Document || (parent.nodeType !== 1 && parent.nodeType !== 11)) throw wrong('HierarchyRequestError', 'The operation would yield an incorrect node tree.')
  if (before && before[PARENT] !== parent) throw wrong('NotFoundError', 'The object can not be found here.')
  if (child instanceof DocumentFragment) {
    while (child[FIRST]) place(parent, child[FIRST], before)
    return child
  }
  if (child.contains(parent)) throw wrong('HierarchyRequestError', 'The operation would yield an incorrect node tree.')
  if (before === child) before = child[NEXT]
  const old = child[PARENT]
  if (old) unplace(child)
  link(parent, child, before)
  emit3(OP_INSERT, parent[ID], child[ID], before ? before[ID] : 0)
  if (observers.size) record(parent, 'childList', {addedNodes: [child], previousSibling: child[PREV], nextSibling: child[NEXT]})
  if (defined.size && child.nodeType === 1 && child[CONNECTED]) arrived(child)
  // A <script> that a script adds to the page runs
  if (child instanceof HTMLScriptElement && child[CONNECTED]) { flush(); native.run(child[ID]) }
  if (child instanceof HTMLLinkElement && child[CONNECTED]) loadLink(child)
  if (child instanceof HTMLMediaElement && child[CONNECTED]) ensureMedia(child)
  return child
}

// Load a <link rel="stylesheet"> or <link rel="preload"> and dispatch its load/error event asynchronously (React 19 Suspense waits on this)
function loadLink(el) {
  if (el._linkLoaded || !el[CONNECTED]) return
  const rel = (el.getAttribute('rel') || '').toLowerCase()
  const href = el.getAttribute('href')
  if (!href || !/\b(stylesheet|preload)\b/.test(rel)) return
  el._linkLoaded = true
  const finish = text => {
    if (text != null) el._linkOk = true
    if (el[CONNECTED]) dispatch(el, new Event(text == null ? 'error' : 'load'))
  }
  const got = native.load(href)
  if (got === false) asks.push([href, null, finish])
  else microtask(() => finish(got))
}

function unplace(child) {
  const parent = child[PARENT]
  if (!parent || parent === document) return child
  if (observers.size) record(parent, 'childList', {removedNodes: [child], previousSibling: child[PREV], nextSibling: child[NEXT]})
  const was = defined.size && child.nodeType === 1 && child[CONNECTED]
  unlink(child)
  emit1(OP_REMOVE, child[ID])
  if (was) left(child)
  return child
}

// Put new things in `parent` in place of all that's in it, as `change` does
function refill(parent, change) {
  const removed = observers.size ? [...parent.childNodes] : null
  const gone = defined.size && parent[CONNECTED] ? sorts(parent) : null
  change()
  if (removed) record(parent, 'childList', {removedNodes: removed, addedNodes: [...parent.childNodes]})
  if (gone) {
    for (const e of gone) if (!e[CONNECTED]) disconnect(e)
    arrived(parent, false)
  }
}

class Node extends EventTarget {
  get nodeName() { return '' }
  get nodeValue() { return null }
  set nodeValue(v) {}
  get parentNode() { return this[PARENT] }
  get parentElement() { const p = this[PARENT]; return p && p.nodeType === 1 ? p : null }
  get childNodes() {
    const out = new NodeList()
    for (let c = this[FIRST]; c; c = c[NEXT]) out.push(c)
    return out
  }
  get firstChild() { return this[FIRST] }
  get lastChild() { return this[LAST] }
  get nextSibling() { return this[NEXT] }
  get previousSibling() { return this[PREV] }
  get textContent() { return collectText(this) }
  set textContent(v) {
    const s = v == null ? '' : String(v)
    refill(this, () => {
      clearChildrenJS(this)
      if (s.length) {
        const tid = --nextId
        const t = initNode(Object.create(Text.prototype), tid, 3, '', s)
        link(this, t, null)
        emit2s(OP_SET_TEXT, this[ID], tid, s)
      } else {
        emit2(OP_SET_TEXT, this[ID], 0)
      }
    })
  }
  get ownerDocument() { return document }
  get isConnected() { return this[CONNECTED] }
  get baseURI() { return native.resolve('') }
  hasChildNodes() { return this[FIRST] !== null }
  appendChild(child) { return place(this, child, null) }
  insertBefore(child, before) { return place(this, child, before ?? null) }
  removeChild(child) {
    if (!(child instanceof Node) || child[PARENT] !== this) throw wrong('NotFoundError', 'The object can not be found here.')
    return unplace(child)
  }
  replaceChild(child, old) {
    if (!(old instanceof Node) || old[PARENT] !== this) throw wrong('NotFoundError', 'The object can not be found here.')
    if (child === old) return old
    place(this, child, old)
    unplace(old)
    return old
  }
  cloneNode(deep = false) { return cloneNodeJS(this, !!deep) }
  contains(other) {
    for (let n = other; n instanceof Node; n = n[PARENT]) if (n === this) return true
    return false
  }
  getRootNode(options) {
    let n = this
    while (n[PARENT]) n = n[PARENT]
    if (options && options.composed && n instanceof ShadowRoot && n.host) return n.host.getRootNode(options)
    return n
  }
  isSameNode(other) { return other === this }
  isEqualNode(other) {
    if (other === this) return true
    if (!(other instanceof Node) || other.nodeType !== this.nodeType) return false
    return this.nodeType === 1 ? other.outerHTML === this.outerHTML : other.textContent === this.textContent
  }
  compareDocumentPosition(other) {
    if (other === this) return 0
    if (this.contains(other)) return 20
    if (other.contains(this)) return 10
    const order = other instanceof Document || this instanceof Document ? 0 : treeOrder(this, other)
    return order === 0 ? 35 : order < 0 ? 4 : 2
  }
  normalize() {}
  lookupNamespaceURI() { return null }
  isDefaultNamespace() { return true }
}
const KINDS = {ELEMENT_NODE: 1, ATTRIBUTE_NODE: 2, TEXT_NODE: 3, CDATA_SECTION_NODE: 4, PROCESSING_INSTRUCTION_NODE: 7, COMMENT_NODE: 8, DOCUMENT_NODE: 9,
  DOCUMENT_TYPE_NODE: 10, DOCUMENT_FRAGMENT_NODE: 11, DOCUMENT_POSITION_DISCONNECTED: 1, DOCUMENT_POSITION_PRECEDING: 2, DOCUMENT_POSITION_FOLLOWING: 4,
  DOCUMENT_POSITION_CONTAINS: 8, DOCUMENT_POSITION_CONTAINED_BY: 16, DOCUMENT_POSITION_IMPLEMENTATION_SPECIFIC: 32}
Object.assign(Node, KINDS)
Object.assign(Node.prototype, KINDS)

// What an element, a document and a fragment share: the elements in them
function parental(proto) {
  Object.defineProperties(proto, Object.getOwnPropertyDescriptors({
    get children() {
      const out = new NodeList()
      for (let c = this[FIRST]; c; c = c[NEXT]) if (c.nodeType === 1) out.push(c)
      return out
    },
    get childElementCount() {
      let n = 0
      for (let c = this[FIRST]; c; c = c[NEXT]) if (c.nodeType === 1) n++
      return n
    },
    get firstElementChild() {
      for (let c = this[FIRST]; c; c = c[NEXT]) if (c.nodeType === 1) return c
      return null
    },
    get lastElementChild() {
      for (let c = this[LAST]; c; c = c[PREV]) if (c.nodeType === 1) return c
      return null
    },
    querySelector(selector) { flush(); return wrap(native.query(scope(this), String(selector), false)[0]) },
    querySelectorAll(selector) { flush(); return list(native.query(scope(this), String(selector), true)) },
    append(...nodes) { for (const n of nodes) this.appendChild(node(n)) },
    prepend(...nodes) { const first = this[FIRST]; for (const n of nodes) this.insertBefore(node(n), first) },
    replaceChildren(...nodes) { while (this[FIRST]) unplace(this[FIRST]); this.append(...nodes) },
  }))
}

// What an element and a run of text share: the nodes beside them
function sibling(proto) {
  Object.defineProperties(proto, Object.getOwnPropertyDescriptors({
    get nextElementSibling() { let n = this[NEXT]; while (n && n.nodeType !== 1) n = n[NEXT]; return n },
    get previousElementSibling() { let n = this[PREV]; while (n && n.nodeType !== 1) n = n[PREV]; return n },
    before(...nodes) { const p = this[PARENT]; if (p) for (const n of nodes) p.insertBefore(node(n), this) },
    after(...nodes) { const p = this[PARENT]; if (!p) return; const next = this[NEXT]; for (const n of nodes) p.insertBefore(node(n), next) },
    replaceWith(...nodes) { const p = this[PARENT]; if (!p) return; const next = this[NEXT]; unplace(this); for (const n of nodes) p.insertBefore(node(n), next) },
    remove() { unplace(this) },
  }))
}

class CharacterData extends Node {
  get data() { return this[DATA] }
  set data(v) {
    const old = observers.size ? this[DATA] : null
    const s = v == null ? '' : String(v)
    this[DATA] = s
    emit1s(OP_SET_DATA, this[ID], s)
    if (observers.size) record(this, 'characterData', {oldValue: old})
  }
  get nodeValue() { return this[DATA] }
  set nodeValue(v) { this.data = v }
  get textContent() { return this[DATA] }
  set textContent(v) { this.data = v }
  get length() { return this[DATA].length }
  appendData(s) { this.data += String(s) }
  substringData(from, count) { return this[DATA].substr(from, count) }
  deleteData(from, count) { const d = this[DATA]; this.data = d.slice(0, from) + d.slice(from + count) }
  insertData(at, s) { const d = this[DATA]; this.data = d.slice(0, at) + String(s) + d.slice(at) }
  replaceData(from, count, s) { const d = this[DATA]; this.data = d.slice(0, from) + String(s) + d.slice(from + count) }
}
sibling(CharacterData.prototype)

class Text extends CharacterData {
  constructor(data = '') {
    super()
    const s = String(data)
    initNode(this, --nextId, 3, '', s)
    emit1s(OP_CREATE_TEXT, this[ID], s)
  }
  get nodeType() { return 3 }
  get nodeName() { return '#text' }
  get wholeText() { return this[DATA] }
  splitText(at) {
    const d = this[DATA], rest = document.createTextNode(d.slice(at))
    this.data = d.slice(0, at)
    if (this[PARENT]) this[PARENT].insertBefore(rest, this[NEXT])
    return rest
  }
}

class Comment extends CharacterData {
  constructor(data = '') {
    super()
    const s = String(data)
    initNode(this, --nextId, 8, '', s)
    emit1s(OP_CREATE_COMMENT, this[ID], s)
  }
  get nodeType() { return 8 }
  get nodeName() { return '#comment' }
}

class DocumentFragment extends Node {
  constructor() {
    super()
    initNode(this, --nextId, 11, '', '')
    emit1(OP_CREATE_FRAG, this[ID])
  }
  get nodeType() { return 11 }
  get nodeName() { return '#document-fragment' }
  getElementById(id) { return this.querySelector('#' + CSS.escape(id)) }
}
parental(DocumentFragment.prototype)

class ShadowRoot extends DocumentFragment {}

// --- what an element's tag says -----------------------------------------------------------

// The words of an attribute, like the classes of `class="a b"`
class DOMTokenList {
  #element; #name; #raw = null; #list = []
  constructor(element, name) { this.#element = element; this.#name = name }
  #words() {
    const cur = this.#element.getAttribute(this.#name) || ''
    if (cur !== this.#raw) {
      this.#raw = cur
      this.#list = cur ? cur.split(/\s+/).filter(Boolean) : []
    }
    return this.#list
  }
  #write(words) {
    this.#list = words
    const text = words.join(' ')
    this.#raw = text
    this.#element.setAttribute(this.#name, text)
  }
  get value() { return this.#element.getAttribute(this.#name) || '' }
  set value(v) { this.#element.setAttribute(this.#name, String(v)) }
  get length() { return this.#words().length }
  item(i) { return this.#words()[i] ?? null }
  contains(word) { return this.#words().includes(String(word)) }
  add(...words) { const all = this.#words(); for (const w of words) if (!all.includes(String(w))) all.push(String(w)); this.#write(all) }
  remove(...words) { const drop = words.map(String); this.#write(this.#words().filter(w => !drop.includes(w))) }
  toggle(word, force) {
    word = String(word)
    const all = this.#words(), idx = all.indexOf(word), has = idx >= 0
    const want = force === undefined ? !has : !!force
    if (want !== has) {
      if (want) all.push(word)
      else all.splice(idx, 1)
      this.#write(all)
    }
    return want
  }
  replace(old, word) {
    const all = this.#words(), i = all.indexOf(String(old))
    if (i < 0) return false
    all[i] = String(word)
    this.#write([...new Set(all)])
    return true
  }
  supports() { return true }
  forEach(f, self) { this.#words().forEach((w, i) => f.call(self, w, i, this)) }
  keys() { return this.#words().keys() }
  values() { return this.#words().values() }
  entries() { return this.#words().entries() }
  [Symbol.iterator]() { return this.#words().values() }
  toString() { return this.value }
}

// The declarations that `style="..."` writes, in order: each name with its value and whether it's !important
function declarations(text) {
  const found = new Map()
  if (!text) return found
  let depth = 0, quote = '', from = 0
  const take = to => {
    const piece = text.slice(from, to), colon = piece.indexOf(':')
    if (colon < 0) return
    const name = piece.slice(0, colon).trim()
    let value = piece.slice(colon + 1).trim()
    const important = /!\s*important$/i.test(value)
    if (important) value = value.replace(/!\s*important$/i, '').trim()
    if (name && value) found.set(name.startsWith('--') ? name : name.toLowerCase(), [value, important])
  }
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (quote) { if (c === '\\') i++; else if (c === quote) quote = '' }
    else if (c === '"' || c === "'") quote = c
    else if (c === '(') depth++
    else if (c === ')') depth = Math.max(0, depth - 1)
    else if (c === ';' && depth === 0) { take(i); from = i + 1 }
  }
  take(text.length)
  return found
}

// `backgroundColor` as CSS writes it: `background-color` (memoized)
const DASHED_CACHE = new Map()
const dashed = name => {
  let d = DASHED_CACHE.get(name)
  if (d !== undefined) return d
  d = name.startsWith('--') ? name : name === 'cssFloat' ? 'float' :
    name.replace(/^(webkit|moz|ms|o)(?=[A-Z])/, '-$1').replace(/[A-Z]/g, c => '-' + c.toLowerCase())
  DASHED_CACHE.set(name, d)
  return d
}

// `element.style`: the declarations of the element's `style`, cached in a Map and flushed lazily
function style(element) {
  const read = () => {
    if (!element[STYLE_DIRTY]) {
      const cur = element[ATTRS].get('style') || ''
      if (!element[STYLE_MAP] || cur !== element[STYLE_RAW]) {
        element[STYLE_RAW] = cur
        element[STYLE_MAP] = declarations(cur)
      }
    }
    return element[STYLE_MAP]
  }
  const write = (found, layoutProp = true) => {
    element[STYLE_MAP] = found
    if (observers.size || element[MADE]) {
      element[STYLE_DIRTY] = false
      element[STYLE_LAYOUT] = false
      dirtyStyles.delete(element)
      let text = ''
      if (found.size) {
        const parts = []
        for (const [k, v] of found) parts.push(`${k}: ${v[0]}${v[1] ? ' !important' : ''}`)
        text = parts.join('; ') + ';'
      }
      element[STYLE_RAW] = text
      text ? element.setAttribute('style', text) : element.removeAttribute('style')
    } else {
      element[STYLE_DIRTY] = true
      if (layoutProp) { element[STYLE_LAYOUT] = true; domVersion++ }
      dirtyStyles.add(element)
    }
  }
  const lower = name => { name = String(name).trim(); return name.startsWith('--') ? name : name.toLowerCase() }
  const methods = {
    getPropertyValue(name) { const d = read().get(lower(name)); return d ? d[0] : '' },
    getPropertyPriority(name) { const d = read().get(lower(name)); return d && d[1] ? 'important' : '' },
    setProperty(name, value, priority = '') {
      const found = read()
      name = lower(name)
      const val = value == null ? '' : String(value).trim()
      const imp = String(priority).toLowerCase() === 'important'
      if (!animApplying) {
        const owned = animOwned.get(element)
        if (owned && owned.has(name)) {
          let saved = animSaved.get(element)
          if (!saved) animSaved.set(element, saved = new Map())
          saved.set(name, val === '' ? null : [val, imp])
          if (!imp) return
        }
      }
      const isLayout = name !== 'opacity' && name !== 'transform' && name !== 'filter' && name !== 'transform-origin'
      if (val === '') found.delete(name)
      else found.set(name, [val, imp])
      write(found, isLayout)
    },
    removeProperty(name) {
      const found = read(), k = lower(name), d = found.get(k)
      if (!animApplying) {
        const owned = animOwned.get(element)
        if (owned && owned.has(k)) {
          let saved = animSaved.get(element)
          if (!saved) animSaved.set(element, saved = new Map())
          const prev = saved.get(k)
          saved.set(k, null)
          return prev ? prev[0] : (d ? d[0] : '')
        }
      }
      const isLayout = k !== 'opacity' && k !== 'transform' && k !== 'filter' && k !== 'transform-origin'
      if (d) { found.delete(k); write(found, isLayout) }
      return d ? d[0] : ''
    },
    item(i) { return [...read().keys()][i] ?? '' },
  }
  return new Proxy(methods, {
    get(target, name) {
      if (typeof name === 'symbol' || name in target) return target[name]
      if (name === 'cssText') { syncStyle(element); return element[ATTRS].get('style') || '' }
      if (name === 'length') return read().size
      if (/^\d+$/.test(name)) return target.item(Number(name))
      return target.getPropertyValue(dashed(name))
    },
    set(target, name, value) {
      if (typeof name === 'symbol') return false
      if (name === 'cssText') {
        element[STYLE_DIRTY] = false
        dirtyStyles.delete(element)
        element[STYLE_MAP] = null
        value ? element.setAttribute('style', String(value)) : element.removeAttribute('style')
        const owned = !animApplying && animOwned.get(element)
        if (owned && owned.size) {
          const decls = read()
          let saved = animSaved.get(element)
          if (!saved) animSaved.set(element, saved = new Map())
          const seen = new Set()
          for (const [p, a] of owned) {
            const d = decls.get(p)
            saved.set(p, d ? [d[0], d[1]] : null)
            seen.add(a)
          }
          for (const a of seen) a._apply(a.currentTime)
        }
      } else target.setProperty(dashed(name), value)
      return true
    },
    has(target, name) { return typeof name === 'string' },
    deleteProperty(target, name) { if (typeof name === 'string') target.removeProperty(dashed(name)); return true },
  })
}

// `getComputedStyle(element)`: what the page's CSS gives the element. It knows the few things that script.jl says, and for the
// rest what the element's own `style` says, falling back to CSS initial values for commonly queried properties.
const COMPUTED_DEFAULTS = {
  'animation-name': 'none', 'animation-duration': '0s', 'animation-delay': '0s',
  'transition-property': 'all', 'transition-duration': '0s', 'transition-delay': '0s',
  'pointer-events': 'auto', 'user-select': 'auto', 'cursor': 'auto', 'will-change': 'auto',
  'transform': 'none', 'filter': 'none', 'backdrop-filter': 'none', 'clip-path': 'none',
}
function computed(element) {
  const own = element.style
  const value = name => {
    flush()
    const got = native.computed(element[ID], name)
    if (got != null) return got
    const inline = own.getPropertyValue(name)
    return inline || COMPUTED_DEFAULTS[name] || ''
  }
  return new Proxy({getPropertyValue: name => value(String(name).trim().toLowerCase()), getPropertyPriority: () => '', item: () => '', length: 0}, {
    get(target, name) { return typeof name === 'symbol' || name in target ? target[name] : name === 'cssText' ? '' : value(dashed(name)) },
    has(target, name) { return typeof name === 'string' },
  })
}

// The `data-*` of a tag, by names like `userName` for `data-user-name`
function dataset(element) {
  const attr = name => 'data-' + name.replace(/[A-Z]/g, c => '-' + c.toLowerCase())
  const names = () => element.getAttributeNames().filter(n => n.startsWith('data-')).map(n => n.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase()))
  return new Proxy({}, {
    get(target, name) { return typeof name === 'symbol' ? undefined : element.getAttribute(attr(name)) ?? undefined },
    set(target, name, value) { element.setAttribute(attr(name), String(value)); return true },
    has(target, name) { return typeof name === 'string' && element.hasAttribute(attr(name)) },
    deleteProperty(target, name) { element.removeAttribute(attr(name)); return true },
    ownKeys() { return names() },
    getOwnPropertyDescriptor(target, name) { return this.has(target, name) ? {value: this.get(target, name), writable: true, enumerable: true, configurable: true} : undefined },
  })
}

class DOMRectReadOnly {
  constructor(x = 0, y = 0, width = 0, height = 0) {
    this.x = Number(x) || 0
    this.y = Number(y) || 0
    this.width = Number(width) || 0
    this.height = Number(height) || 0
  }
  get top() { return Math.min(this.y, this.y + this.height) }
  get right() { return Math.max(this.x, this.x + this.width) }
  get bottom() { return Math.max(this.y, this.y + this.height) }
  get left() { return Math.min(this.x, this.x + this.width) }
  toJSON() { return {x: this.x, y: this.y, width: this.width, height: this.height, left: this.left, top: this.top, right: this.right, bottom: this.bottom} }
  static fromRect(r = {}) { return new this(r.x, r.y, r.width, r.height) }
}
class DOMRect extends DOMRectReadOnly {}
const rectangle = (x, y, width, height) => new DOMRect(x, y, width, height)

// --- elements -----------------------------------------------------------------------------

const STYLE = Symbol('style'), CLASSES = Symbol('classes'), DATASET = Symbol('dataset')

class Element extends Node {
  get nodeType() { return 1 }
  get localName() { return this[TAG] }
  get tagName() { return this[TAG_UPPER] }
  get nodeName() { return this[TAG_UPPER] }
  get namespaceURI() { return 'http://www.w3.org/1999/xhtml' }
  get prefix() { return null }

  getAttribute(name) {
    name = String(name).toLowerCase()
    if (name === 'style') syncStyle(this)
    const v = this[ATTRS].get(name)
    return v === undefined ? null : v
  }
  setAttribute(name, value) {
    name = String(name).toLowerCase()
    value = String(value)
    if (name === 'style') {
      this[STYLE_DIRTY] = false
      dirtyStyles.delete(this)
      this[STYLE_MAP] = null
      this[STYLE_RAW] = value
    }
    const old = observers.size || this[MADE] || (name === 'id' && this[CONNECTED] && !this[IN_SHADOW]) ? (this[ATTRS].get(name) ?? null) : null
    if (name === 'id' && this[CONNECTED] && !this[IN_SHADOW] && old !== value) {
      if (old) removeId(old, this)
      if (value) addId(value, this)
    }
    this[ATTRS].set(name, value)
    emit1s2(OP_SET_ATTR, this[ID], name, value)
    if (name === 'src' && this instanceof HTMLImageElement) loadImage(this, value)
    if (name === 'src' && this instanceof HTMLMediaElement) loadMedia(this, value)
    if (name === 'src' && this instanceof HTMLMediaElement) loadMedia(this, '')
    if (name.startsWith('on') && this[HANDLERS]) delete this[HANDLERS][name.slice(2)]
    if (observers.size) record(this, 'attributes', {attributeName: name, oldValue: old})
    if (this[MADE]) changed(this, name, old, value)
  }
  removeAttribute(name) {
    name = String(name).toLowerCase()
    if (name === 'style') syncStyle(this)
    const old = this[ATTRS].get(name)
    if (old === undefined) return
    if (name === 'style') {
      this[STYLE_MAP] = null
      this[STYLE_RAW] = ''
    }
    if (name === 'id' && this[CONNECTED] && !this[IN_SHADOW]) removeId(old, this)
    this[ATTRS].delete(name)
    emit1s(OP_REMOVE_ATTR, this[ID], name)
    if (name === 'src' && this instanceof HTMLMediaElement) loadMedia(this, '')
    if (name.startsWith('on') && this[HANDLERS]) delete this[HANDLERS][name.slice(2)]
    if (observers.size) record(this, 'attributes', {attributeName: name, oldValue: old})
    if (this[MADE]) changed(this, name, old, null)
  }
  hasAttribute(name) {
    name = String(name).toLowerCase()
    if (name === 'style') syncStyle(this)
    return this[ATTRS].has(name)
  }
  toggleAttribute(name, force) {
    const has = this.hasAttribute(name), want = force === undefined ? !has : !!force
    if (want !== has) want ? this.setAttribute(name, '') : this.removeAttribute(name)
    return want
  }
  getAttributeNames() { syncStyle(this); return [...this[ATTRS].keys()] }
  hasAttributes() { syncStyle(this); return this[ATTRS].size > 0 }
  getAttributeNS(ns, name) { return this.getAttribute(name) }
  setAttributeNS(ns, name, value) { this.setAttribute(String(name).replace(/^.*:/, ''), value) }
  removeAttributeNS(ns, name) { this.removeAttribute(name) }
  hasAttributeNS(ns, name) { return this.hasAttribute(name) }
  getAttributeNode(name) { const k = String(name).toLowerCase(), value = this.getAttribute(k); return value == null ? null : {name: k, localName: k, nodeName: k, value, nodeValue: value, ownerElement: this, specified: true} }
  setAttributeNode(attr) {
    if (!attr || attr.name == null) return null
    const prev = this.getAttributeNode(attr.name)
    this.setAttribute(attr.name, attr.value ?? '')
    return prev
  }
  removeAttributeNode(attr) {
    if (!attr || attr.name == null) throw wrong('NotFoundError', 'The attribute could not be found.')
    this.removeAttribute(attr.name)
    return attr
  }
  get attributes() {
    const el = this
    const makeAttr = (k, v) => ({name: k, localName: k, nodeName: k, value: v, nodeValue: v, ownerElement: el, specified: true})
    const entries = () => { syncStyle(el); return [...el[ATTRS].entries()] }
    const map = {
      item(i) { const e = entries()[i]; return e ? makeAttr(e[0], e[1]) : null },
      getNamedItem(name) { return el.getAttributeNode(name) },
      setNamedItem(attr) { return el.setAttributeNode(attr) },
      removeNamedItem(name) { const a = el.getAttributeNode(name); if (a) el.removeAttribute(a.name); return a },
      [Symbol.iterator]() { return entries().map(([k, v]) => makeAttr(k, v))[Symbol.iterator]() },
    }
    return new Proxy(map, {
      get(target, prop) {
        if (prop === 'length') { syncStyle(el); return el[ATTRS].size }
        if (typeof prop === 'symbol' || prop in target) return target[prop]
        if (/^\d+$/.test(prop)) return target.item(Number(prop))
        return el.getAttributeNode(prop) ?? undefined
      },
      has(target, prop) {
        if (prop === 'length' || prop in target) return true
        if (typeof prop === 'string' && /^\d+$/.test(prop)) { syncStyle(el); return Number(prop) < el[ATTRS].size }
        return typeof prop === 'string' && el.hasAttribute(prop)
      },
      ownKeys() {
        const list = entries()
        const keys = list.map((_, i) => String(i))
        for (const [k] of list) if (!(k in map)) keys.push(k)
        return keys
      },
      getOwnPropertyDescriptor(target, prop) {
        if (typeof prop === 'string' && /^\d+$/.test(prop)) {
          const a = target.item(Number(prop))
          return a ? {configurable: true, enumerable: true, value: a} : undefined
        }
        return undefined
      },
    })
  }

  get id() { return this[ATTRS].get('id') ?? '' }
  set id(v) { this.setAttribute('id', v) }
  get className() { return this[ATTRS].get('class') ?? '' }
  set className(v) { this.setAttribute('class', v) }
  get classList() { return this[CLASSES] || (this[CLASSES] = new DOMTokenList(this, 'class')) }
  set classList(v) { this.setAttribute('class', v) }
  get slot() { return this[ATTRS].get('slot') ?? '' }

  get innerHTML() { flush(); return native.html(this[ID]) }
  set innerHTML(v) {
    refill(this, () => {
      flush()
      clearChildrenJS(this)
      const snap = native.setHTML(this[ID], v == null ? '' : String(v))
      hydrate(snap[0], snap[1], this)
    })
  }
  get outerHTML() { flush(); return native.outer(this[ID]) }
  set outerHTML(v) {
    const p = this[PARENT]
    if (!p || p === document) throw wrong('NoModificationAllowedError', 'The object can not be modified.')
    flush()
    const snap = native.parse(p[ID], String(v))
    p.insertBefore(hydrate(snap[0], snap[1]), this)
    unplace(this)
  }
  insertAdjacentElement(where, element) {
    where = String(where).toLowerCase()
    const p = this[PARENT]
    if (where === 'beforebegin') { if (!p) return null; p.insertBefore(element, this) }
    else if (where === 'afterbegin') this.insertBefore(element, this[FIRST])
    else if (where === 'beforeend') this.appendChild(element)
    else if (where === 'afterend') { if (!p) return null; p.insertBefore(element, this[NEXT]) }
    else throw wrong('SyntaxError', 'The string did not match the expected pattern.')
    return element
  }
  insertAdjacentHTML(where, html) {
    const inside = /^(afterbegin|beforeend)$/i.test(where) ? this : this[PARENT]
    if (!inside || inside === document) throw wrong('NoModificationAllowedError', 'The object can not be modified.')
    flush()
    const snap = native.parse(inside[ID], String(html))
    this.insertAdjacentElement(where, hydrate(snap[0], snap[1]))
  }
  insertAdjacentText(where, text) { this.insertAdjacentElement(where, document.createTextNode(String(text))) }

  matches(selector) { flush(); return native.matches(this[ID], String(selector)) }
  closest(selector) { flush(); return wrap(native.closest(this[ID], String(selector))) }
  getElementsByTagName(tag) { return collectByTag(this, String(tag).toLowerCase(), false, new NodeList()) }
  getElementsByClassName(names) {
    const words = String(names).split(/\s+/).filter(Boolean)
    return words.length ? collectByClass(this, words, new NodeList()) : new NodeList()
  }

  // An element's rectangle is from the corner of the window, so it's higher by as far as the page is scrolled
  getClientRects() {
    flush()
    const flat = native.rects(this[ID]), all = [], scrolled = native.scroll()
    for (let i = 0; i < flat.length; i += 4) all.push(rectangle(flat[i], flat[i + 1] - scrolled, flat[i + 2], flat[i + 3]))
    return all
  }
  getBoundingClientRect() {
    const all = this.getClientRects()
    if (!all.length) return rectangle(0, 0, 0, 0)
    const left = Math.min(...all.map(r => r.left)), top = Math.min(...all.map(r => r.top))
    return rectangle(left, top, Math.max(...all.map(r => r.right)) - left, Math.max(...all.map(r => r.bottom)) - top)
  }
  get clientWidth() { return this[ID] === ROOT ? native.window()[0] : Math.round(this.getBoundingClientRect().width) }
  get clientHeight() { return this[ID] === ROOT ? native.window()[1] : Math.round(this.getBoundingClientRect().height) }
  get clientLeft() { return 0 }
  get clientTop() { return 0 }
  get scrollWidth() { return this.clientWidth }
  get scrollHeight() { return this[ID] === ROOT ? Math.round(this.getBoundingClientRect().height) : this.clientHeight }
  get scrollLeft() { return 0 }
  set scrollLeft(v) {}
  // Only the page scrolls, so only its <html> and its <body> say how far
  get scrollTop() { return this[ID] === ROOT || this === document.body ? native.scroll() : 0 }
  set scrollTop(v) { if (this[ID] === ROOT || this === document.body) native.scrollTo(Number(v) || 0) }
  scrollIntoView() { if (this.isConnected) native.scrollTo(native.scroll() + this.getBoundingClientRect().top) }
  scrollTo(x, y) { if (this[ID] === ROOT || this === document.body) scrollTo(x, y) }
  scroll(x, y) { this.scrollTo(x, y) }
  scrollBy(x, y) { if (this[ID] === ROOT || this === document.body) scrollBy(x, y) }
  checkVisibility(options = {}) {
    if (!this.isConnected) return false
    const cs = computed(this)
    if (cs.display === 'none') return false
    if (options && options.checkVisibilityCSS && cs.visibility === 'hidden') return false
    if (options && options.checkOpacity && Number(cs.opacity) === 0) return false
    return true
  }
  animate(keyframes, options) { return animateElement(this, keyframes, options) }
  getAnimations(options = {}) { return getElementAnimations(this, !!(options && options.subtree)) }
  setPointerCapture(pointerId) {
    pointerId = Number(pointerId)
    captured.set(pointerId, this)
    dispatch(this, new PointerEvent('gotpointercapture', {bubbles: true, pointerId}))
  }
  releasePointerCapture(pointerId) {
    pointerId = Number(pointerId)
    if (captured.get(pointerId) === this) {
      captured.delete(pointerId)
      dispatch(this, new PointerEvent('lostpointercapture', {bubbles: true, pointerId}))
    }
  }
  hasPointerCapture(pointerId) { return captured.get(Number(pointerId)) === this }
  // The element has the mouse to itself: see "the mouse to itself" below
  requestPointerLock() {
    if (!this.isConnected) {
      microtask(() => dispatch(document, new Event('pointerlockerror', {bubbles: true})))
      return Promise.reject(wrong('WrongDocumentError', 'An element that is not in the page can not have the mouse.'))
    }
    lock(this)
    return Promise.resolve()
  }
  requestFullscreen() { return Promise.reject(new TypeError('Fullscreen is not supported')) }
}
parental(Element.prototype)
sibling(Element.prototype)

// Make a property of the objects of a class say what an attribute of the tag says
function reflect(C, names, kind = 'text') {
  for (const entry of names) {
    const [prop, attr] = Array.isArray(entry) ? entry : [entry, entry.toLowerCase()]
    Object.defineProperty(C.prototype, prop, kind === 'flag' ? {
      configurable: true, enumerable: true,
      get() { return this.hasAttribute(attr) },
      set(v) { v ? this.setAttribute(attr, '') : this.removeAttribute(attr) },
    } : kind === 'number' ? {
      configurable: true, enumerable: true,
      get() { return Number(this.getAttribute(attr)) || 0 },
      set(v) { this.setAttribute(attr, String(v)) },
    } : kind === 'address' ? {
      configurable: true, enumerable: true,
      get() { const v = this.getAttribute(attr); return v == null ? '' : native.resolve(v) },
      set(v) { this.setAttribute(attr, String(v)) },
    } : {
      configurable: true, enumerable: true,
      get() { return this.getAttribute(attr) ?? '' },
      set(v) { this.setAttribute(attr, String(v)) },
    })
  }
}

class HTMLElement extends Element {
  // Only a class that the page defined is made with `new`: `super()` in its constructor gives the element that it's
  // made for, an element of the page when one is upgraded, or else a new element of its name
  constructor() {
    if (upgrading) { const e = upgrading; upgrading = null; return e }
    const name = NAMES.get(new.target)
    if (name === undefined) throw new TypeError('Illegal constructor')
    const e = initNode(Object.create(new.target.prototype), --nextId, 1, name, '')
    emit1s(OP_CREATE_EL, e[ID], name)
    e[MADE] = true
    return e
  }
  get style() { return this[STYLE] || (this[STYLE] = style(this)) }
  set style(v) { this.setAttribute('style', String(v)) }
  get dataset() { return this[DATASET] || (this[DATASET] = dataset(this)) }
  get innerText() { return this.textContent }
  set innerText(v) { this.textContent = v }
  get outerText() { return this.textContent }
  get offsetWidth() { return Math.round(this.getBoundingClientRect().width) }
  get offsetHeight() { return Math.round(this.getBoundingClientRect().height) }
  get offsetParent() {
    if (this === document.body || this[ID] === ROOT || !this.isConnected) return null
    const selfPos = getComputedStyle(this).position
    if (selfPos === 'fixed' || getComputedStyle(this).display === 'none') return null
    const isStatic = selfPos === 'static'
    for (let p = this.parentElement; p; p = p.parentElement) {
      if (p === document.body) return p
      if (getComputedStyle(p).position !== 'static') return p
      if (isStatic && (p.localName === 'td' || p.localName === 'th' || p.localName === 'table')) return p
    }
    return document.body
  }
  get offsetLeft() {
    const r = this.getBoundingClientRect()
    const op = this.offsetParent
    if (!op) return Math.round(r.left)
    if (op === document.body && getComputedStyle(op).position === 'static') return Math.round(r.left)
    const pr = op.getBoundingClientRect()
    return Math.round(r.left - pr.left - (parseFloat(getComputedStyle(op).borderLeftWidth) || 0))
  }
  get offsetTop() {
    const r = this.getBoundingClientRect()
    const op = this.offsetParent
    if (!op) return Math.round(r.top)
    if (op === document.body && getComputedStyle(op).position === 'static') return Math.round(r.top + native.scroll())
    const pr = op.getBoundingClientRect()
    return Math.round(r.top - pr.top - (parseFloat(getComputedStyle(op).borderTopWidth) || 0))
  }
  get isContentEditable() { return false }
  get tabIndex() { const v = this.getAttribute('tabindex'); return v == null ? (/^(a|button|input|select|textarea)$/.test(this.localName) ? 0 : -1) : Number(v) || 0 }
  set tabIndex(v) { this.setAttribute('tabindex', String(v)) }
  focus() {
    const old = document.activeElement
    if (old === this) return
    if (old && old !== document.body) old.blur()
    focused = this
    flush()
    native.focused(this[ID])
    dispatch(this, new FocusEvent('focus', {relatedTarget: old}))
    dispatch(this, new FocusEvent('focusin', {bubbles: true, relatedTarget: old}))
  }
  blur() {
    if (focused !== this) return
    focused = null
    native.focused(0)
    dispatch(this, new FocusEvent('blur'))
    dispatch(this, new FocusEvent('focusout', {bubbles: true}))
  }
  click() { click(this, 0, 0) }
  attachShadow(init = {}) {
    if (this[SHADOW]) throw wrong('NotSupportedError', 'The element already has a shadow tree.')
    const root = new ShadowRoot()
    let shadowAdoptions = []
    const syncShadowAdopted = changed => {
      if (changed && !shadowAdoptions.includes(changed)) return
      const text = shadowAdoptions.filter(s => s instanceof CSSStyleSheet && !s.disabled).map(s => {
        const all = s[RULES].join('\n')
        return s.media.mediaText ? `@media ${s.media.mediaText} {\n${all}\n}` : all
      }).join('\n')
      flush()
      native.setShadowAdopted(root[ID], text)
    }
    shadowAdoptedSyncers.add(syncShadowAdopted)
    const takeShadow = list => new Proxy(list, {
      set(target, key, value) { target[key] = value; syncShadowAdopted(); return true },
      deleteProperty(target, key) { delete target[key]; syncShadowAdopted(); return true },
    })
    Object.defineProperties(root, {
      host: {value: this}, mode: {value: init.mode === 'closed' ? 'closed' : 'open'}, delegatesFocus: {value: !!init.delegatesFocus},
      innerHTML: {
        get() { flush(); return native.html(root[ID]) },
        set(v) {
          refill(root, () => {
            flush()
            clearChildrenJS(root)
            const snap = native.setHTML(root[ID], v == null ? '' : String(v))
            hydrate(snap[0], snap[1], root)
          })
        },
      },
      adoptedStyleSheets: {
        get: () => takeShadow(shadowAdoptions),
        set(v) { shadowAdoptions = [...v]; syncShadowAdopted() },
      },
      styleSheets: {
        get() {
          const out = []
          for (const el of root.querySelectorAll('style, link[rel~="stylesheet"]')) {
            const sh = el.sheet
            if (sh) out.push(sh)
          }
          return out
        },
      },
      getElementById: {value(id) { return root.querySelector('#' + CSS.escape(String(id))) }},
      activeElement: {get: () => null},
    })
    this[SHADOW] = root
    root[IN_SHADOW] = true
    if (this[CONNECTED]) setConnected(root, true, true)
    flush()
    native.attachShadow(this[ID], root[ID])
    return root
  }
  get shadowRoot() { const root = this[SHADOW]; return root && root.mode === 'open' ? root : null }
}
reflect(HTMLElement, ['title', 'lang', 'dir', 'role', ['accessKey', 'accesskey']])
reflect(HTMLElement, ['hidden', 'draggable', 'inert'], 'flag')
handlers(HTMLElement.prototype)

class SVGElement extends Element {
  get namespaceURI() { return 'http://www.w3.org/2000/svg' }
  get tagName() { return this[TAG] }
  get style() { return this[STYLE] || (this[STYLE] = style(this)) }
  get dataset() { return this[DATASET] || (this[DATASET] = dataset(this)) }
  get ownerSVGElement() { return this.localName === 'svg' ? null : this.closest('svg') }
  focus() {}
  blur() {}
}
handlers(SVGElement.prototype)

// A class for the elements of some tags, with the name that a browser gives it
function tags(name, names, base = HTMLElement, members = null) {
  const C = {[name]: class extends base {}}[name]
  if (members) Object.defineProperties(C.prototype, Object.getOwnPropertyDescriptors(members))
  for (const tag of names) classes[tag] = C
  global[name] = C
  return C
}

for (const tag of ['symbol', 'lineargradient', 'radialgradient', 'stop', 'clippath', 'mask', 'pattern', 'tspan', 'textpath', 'foreignobject', 'marker', 'filter']) classes[tag] = SVGElement
const SVGGraphicsElement = tags('SVGGraphicsElement', [], SVGElement)
tags('SVGSVGElement', ['svg'], SVGGraphicsElement)
tags('SVGGElement', ['g'], SVGGraphicsElement)
tags('SVGPathElement', ['path'], SVGGraphicsElement)
tags('SVGCircleElement', ['circle'], SVGGraphicsElement)
tags('SVGEllipseElement', ['ellipse'], SVGGraphicsElement)
tags('SVGRectElement', ['rect'], SVGGraphicsElement)
tags('SVGLineElement', ['line'], SVGGraphicsElement)
tags('SVGPolylineElement', ['polyline'], SVGGraphicsElement)
tags('SVGPolygonElement', ['polygon'], SVGGraphicsElement)
tags('SVGTextElement', ['text'], SVGGraphicsElement)
tags('SVGUseElement', ['use'], SVGGraphicsElement)
tags('SVGDefsElement', ['defs'], SVGGraphicsElement)
tags('SVGImageElement', ['image'], SVGGraphicsElement)

tags('HTMLHtmlElement', ['html'])
tags('HTMLHeadElement', ['head'])
tags('HTMLBodyElement', ['body'])
tags('HTMLTitleElement', ['title'], HTMLElement, {get text() { return this.textContent }, set text(v) { this.textContent = v }})
tags('HTMLMetaElement', ['meta'])
tags('HTMLDivElement', ['div'])
tags('HTMLSpanElement', ['span'])
tags('HTMLParagraphElement', ['p'])
tags('HTMLHeadingElement', ['h1', 'h2', 'h3', 'h4', 'h5', 'h6'])
tags('HTMLPreElement', ['pre'])
tags('HTMLBRElement', ['br'])
tags('HTMLHRElement', ['hr'])
tags('HTMLUListElement', ['ul'])
tags('HTMLOListElement', ['ol'])
tags('HTMLLIElement', ['li'])
tags('HTMLTableElement', ['table'], HTMLElement, {
  get rows() { return this.querySelectorAll('tr') },
  get tBodies() { return this.children.filter(e => e.localName === 'tbody') },
})
tags('HTMLTableSectionElement', ['tbody', 'thead', 'tfoot'], HTMLElement, {get rows() { return this.children.filter(e => e.localName === 'tr') }})
tags('HTMLTableRowElement', ['tr'], HTMLElement, {get cells() { return this.children.filter(e => e.localName === 'td' || e.localName === 'th') }})
reflect(tags('HTMLTableCellElement', ['td', 'th']), ['colSpan', 'rowSpan'], 'number')
const HTMLIFrameElement = tags('HTMLIFrameElement', ['iframe'], HTMLElement, {
  get contentWindow() {
    if (!this[CONNECTED]) return null
    if (!this._contentWindow) {
      const el = this
      this._contentWindow = {
        postMessage(data, targetOrigin = '*') {
          flush()
          let json
          try { json = JSON.stringify(data === undefined ? null : data) } catch (_) { json = 'null' }
          native.postFrame(el[ID], json, String(targetOrigin ?? '*'))
        },
        focus() {}, blur() {}, close() {},
      }
    }
    return this._contentWindow
  },
  get contentDocument() { return null },
  get sandbox() { return this._sandbox ??= new DOMTokenList(this, 'sandbox') },
  set sandbox(v) { this.setAttribute('sandbox', String(v)) },
})
reflect(HTMLIFrameElement, ['name', 'width', 'height', 'allow', 'loading', 'srcdoc', ['referrerPolicy', 'referrerpolicy']])
reflect(HTMLIFrameElement, ['src'], 'address')
reflect(HTMLIFrameElement, [['allowFullscreen', 'allowfullscreen']], 'flag')
const HTMLSlotElement = tags('HTMLSlotElement', ['slot'], HTMLElement, {
  assignedNodes(options) {
    const root = this.getRootNode()
    const host = root && root.host
    const out = []
    if (host) {
      const slotName = this.getAttribute('name') || ''
      for (let c = host[FIRST]; c; c = c[NEXT]) {
        const target = c.nodeType === 1 ? (c.getAttribute('slot') || '') : ''
        if (target === slotName) out.push(c)
      }
    }
    if (!out.length && options && options.flatten) {
      for (let c = this[FIRST]; c; c = c[NEXT]) out.push(c)
    }
    return out
  },
  assignedElements(options) {
    return this.assignedNodes(options).filter(n => n.nodeType === 1)
  },
})
reflect(HTMLSlotElement, ['name'])
const playingMedia = new Set()

function mediaSrc(el) {
  const s = (el.getAttribute('src') || '').trim()
  if (s) return s
  for (let c = el[FIRST]; c; c = c[NEXT]) {
    if (c.nodeType === 1 && c[TAG] === 'source') {
      const ss = (c.getAttribute('src') || '').trim()
      if (ss) return ss
    }
  }
  return ''
}

function emptyRanges() {
  return {length: 0, start() { throw new DOMException('Index out of range', 'IndexSizeError') }, end() { throw new DOMException('Index out of range', 'IndexSizeError') }}
}

function fullRanges(dur) {
  if (!Number.isFinite(dur) || dur <= 0) return emptyRanges()
  return {length: 1, start(i) { if (i !== 0) throw new DOMException('Index out of range', 'IndexSizeError'); return 0 }, end(i) { if (i !== 0) throw new DOMException('Index out of range', 'IndexSizeError'); return dur }}
}

function applyMediaResult(el, src, got, asyncEvents) {
  if (el._mediaSrc !== src) return
  if (got && got.length >= 3) {
    el._duration = Number(got[0])
    el._videoWidth = Number(got[1]) || 0
    el._videoHeight = Number(got[2]) || 0
    el._readyState = 4
    el._networkState = 1
    el._mediaError = null
    const fire = () => {
      if (el._mediaSrc !== src) return
      dispatch(el, new Event('durationchange'))
      dispatch(el, new Event('loadedmetadata'))
      dispatch(el, new Event('loadeddata'))
      dispatch(el, new Event('canplay'))
      dispatch(el, new Event('canplaythrough'))
      if (el.autoplay && el._paused) el.play().catch(() => {})
    }
    asyncEvents ? microtask(fire) : fire()
  } else {
    el._readyState = 0
    el._networkState = 3
    el._mediaError = {code: 4, message: 'MEDIA_ERR_SRC_NOT_SUPPORTED'}
    const fireErr = () => { if (el._mediaSrc === src) dispatch(el, new Event('error')) }
    asyncEvents ? microtask(fireErr) : fireErr()
  }
}

function loadMedia(el, src) {
  src = String(src ?? '').trim()
  el._mediaSrc = src
  el._mediaLoaded = true
  el._readyState = 0
  el._duration = NaN
  el._videoWidth = 0
  el._videoHeight = 0
  el._mediaError = null
  playingMedia.delete(el)
  if (!src) {
    el._networkState = 0
    el._paused = true
    return
  }
  el._networkState = 2
  flush()
  const got = native.loadMedia(el[ID], src)
  if (got === false) {
    asks.push([src, 'media', res => applyMediaResult(el, src, res, false), el])
  } else {
    applyMediaResult(el, src, got, true)
  }
}

function ensureMedia(el) {
  const src = mediaSrc(el)
  if (!el._mediaLoaded || (src && src !== el._mediaSrc)) loadMedia(el, src)
}

function stepMedia(now) {
  if (!playingMedia.size) return
  for (const el of [...playingMedia]) {
    if (!el[CONNECTED] || el._paused) { playingMedia.delete(el); continue }
    flush()
    const spot = native.mediaSpot(el[ID])
    const t = spot ? Number(spot[0]) : 0
    const going = spot ? spot[1] > 0.5 : false
    if (!going && Number.isFinite(el._duration) && el._duration > 0 && t >= el._duration - 1e-4 && !el.loop) {
      el._paused = true
      playingMedia.delete(el)
      dispatch(el, new Event('timeupdate'))
      dispatch(el, new Event('ended'))
    } else if (now - (el._lastTimeUpdate || 0) >= 250) {
      el._lastTimeUpdate = now
      dispatch(el, new Event('timeupdate'))
    }
  }
}

const HTMLMediaElement = tags('HTMLMediaElement', [], HTMLElement, {
  NETWORK_EMPTY: 0, NETWORK_IDLE: 1, NETWORK_LOADING: 2, NETWORK_NO_SOURCE: 3,
  HAVE_NOTHING: 0, HAVE_METADATA: 1, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA: 4,
  addEventListener(type, listener, options) {
    EventTarget.prototype.addEventListener.call(this, type, listener, options)
    if (type === 'loadedmetadata' || type === 'loadeddata' || type === 'canplay' || type === 'canplaythrough') ensureMedia(this)
  },
  get readyState() { ensureMedia(this); return this._readyState ?? 0 },
  get networkState() { ensureMedia(this); return this._networkState ?? 0 },
  get duration() { ensureMedia(this); return this._duration ?? NaN },
  get currentSrc() { const s = mediaSrc(this); return s ? native.resolve(s) : '' },
  get currentTime() {
    ensureMedia(this)
    if (!this._mediaSrc) return 0
    flush()
    const spot = native.mediaSpot(this[ID])
    return spot ? Number(spot[0]) : 0
  },
  set currentTime(v) {
    const t = Number(v)
    if (!Number.isFinite(t)) return
    ensureMedia(this)
    flush()
    native.mediaSeek(this[ID], Math.max(0, t))
    dispatch(this, new Event('seeking'))
    dispatch(this, new Event('seeked'))
    dispatch(this, new Event('timeupdate'))
  },
  get paused() {
    if (this._paused === undefined) return !this.hasAttribute('autoplay')
    return !!this._paused
  },
  get ended() {
    const d = this.duration
    return Number.isFinite(d) && d > 0 && !this.loop && this.currentTime >= d - 1e-4
  },
  get muted() { return this._muted !== undefined ? !!this._muted : this.hasAttribute('muted') },
  set muted(v) { this._muted = !!v },
  get volume() { return this._volume ?? 1 },
  set volume(v) { this._volume = Math.max(0, Math.min(1, Number(v) || 0)) },
  get playbackRate() { return this._playbackRate ?? 1 },
  set playbackRate(v) { this._playbackRate = Number(v) || 1 },
  get defaultPlaybackRate() { return this._defaultPlaybackRate ?? 1 },
  set defaultPlaybackRate(v) { this._defaultPlaybackRate = Number(v) || 1 },
  get error() { return this._mediaError ?? null },
  get buffered() { return fullRanges(this.duration) },
  get seekable() { return fullRanges(this.duration) },
  get played() { return fullRanges(this.currentTime) },
  load() { loadMedia(this, mediaSrc(this)) },
  play() {
    ensureMedia(this)
    const wasPaused = this.paused
    this._paused = false
    this._lastTimeUpdate = native.now()
    playingMedia.add(this)
    flush()
    native.mediaPlay(this[ID])
    return new Promise(resolve => {
      microtask(() => {
        if (!this._paused) {
          if (wasPaused) dispatch(this, new Event('play'))
          if ((this._readyState ?? 0) >= 2) dispatch(this, new Event('playing'))
        }
        resolve()
      })
    })
  },
  pause() {
    if (this.paused) return
    this._paused = true
    playingMedia.delete(this)
    flush()
    native.mediaPause(this[ID])
    microtask(() => { if (this._paused) dispatch(this, new Event('pause')) })
  },
  canPlayType(type) {
    const t = String(type || '').toLowerCase()
    if (/^video\/(mp4|quicktime|x-m4v)/.test(t)) return 'probably'
    if (/^(video|audio)\//.test(t)) return 'maybe'
    return ''
  },
})
Object.assign(HTMLMediaElement, {
  NETWORK_EMPTY: 0, NETWORK_IDLE: 1, NETWORK_LOADING: 2, NETWORK_NO_SOURCE: 3,
  HAVE_NOTHING: 0, HAVE_METADATA: 1, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA: 4,
})
reflect(HTMLMediaElement, ['preload', ['crossOrigin', 'crossorigin']])
reflect(HTMLMediaElement, ['autoplay', 'loop', 'controls', ['defaultMuted', 'muted']], 'flag')
reflect(HTMLMediaElement, ['src'], 'address')

const HTMLVideoElement = tags('HTMLVideoElement', ['video'], HTMLMediaElement, {
  get videoWidth() { ensureMedia(this); return this._videoWidth ?? 0 },
  get videoHeight() { ensureMedia(this); return this._videoHeight ?? 0 },
  get width() { return Number(this.getAttribute('width')) || 0 },
  set width(v) { this.setAttribute('width', String(v)) },
  get height() { return Number(this.getAttribute('height')) || 0 },
  set height(v) { this.setAttribute('height', String(v)) },
})
reflect(HTMLVideoElement, ['poster'], 'address')
reflect(HTMLVideoElement, [['playsInline', 'playsinline']], 'flag')

const HTMLAudioElement = tags('HTMLAudioElement', ['audio'], HTMLMediaElement)
tags('HTMLUnknownElement', [])

const HTMLAnchorElement = tags('HTMLAnchorElement', ['a', 'area'], HTMLElement, {
  get text() { return this.textContent },
  toString() { return this.href },
})
reflect(HTMLAnchorElement, ['target', 'rel', 'download', 'hreflang', 'type'])
reflect(HTMLAnchorElement, ['href'], 'address')
for (const part of ['protocol', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin']) {
  Object.defineProperty(HTMLAnchorElement.prototype, part, {configurable: true, get() { return new URL(this.href)[part] }})
}

function loadImage(el, src) {
  src = String(src ?? '').trim()
  el._imgSrc = src
  if (!src) { el._imgComplete = true; el._imgReady = Promise.resolve(); return }
  el._imgComplete = false
  let resReady
  el._imgReady = new Promise(r => { resReady = r })
  askImage(src, ok => {
    if (el._imgSrc !== src) return
    el._imgComplete = true
    if (resReady) resReady()
    dispatch(el, new Event(ok ? 'load' : 'error'))
  })
}

const HTMLImageElement = tags('HTMLImageElement', ['img'], HTMLElement, {
  get complete() { return this._imgComplete !== false },
  get naturalWidth() { return this.width },
  get naturalHeight() { return this.height },
  get width() { return Number(this.getAttribute('width')) || Math.round(this.getBoundingClientRect().width) },
  set width(v) { this.setAttribute('width', String(v)) },
  get height() { return Number(this.getAttribute('height')) || Math.round(this.getBoundingClientRect().height) },
  set height(v) { this.setAttribute('height', String(v)) },
  decode() { return this._imgReady || Promise.resolve() },
})
reflect(HTMLImageElement, ['alt', 'srcset', 'sizes', 'loading', 'decoding', ['crossOrigin', 'crossorigin']])
reflect(HTMLImageElement, ['src'], 'address')

const HTMLScriptElement = tags('HTMLScriptElement', ['script'], HTMLElement, {get text() { return this.textContent }, set text(v) { this.textContent = v }})
reflect(HTMLScriptElement, ['type', 'charset', ['crossOrigin', 'crossorigin'], 'integrity'])
reflect(HTMLScriptElement, ['src'], 'address')
reflect(HTMLScriptElement, ['async', 'defer', ['noModule', 'nomodule']], 'flag')

const HTMLLinkElement = tags('HTMLLinkElement', ['link'], HTMLElement, {
  addEventListener(type, listener, options) {
    EventTarget.prototype.addEventListener.call(this, type, listener, options)
    if (type === 'load' && this[CONNECTED] && !this._linkLoaded) loadLink(this)
  },
  get sheet() {
    if (!this[CONNECTED] || !/\bstylesheet\b/i.test(this.getAttribute('rel') || '')) return null
    if (!this._linkLoaded || this._linkOk) {
      if (!this._sheet) { this._sheet = new CSSStyleSheet(); this._sheet.ownerNode = this }
      return this._sheet
    }
    return null
  },
})
reflect(HTMLLinkElement, ['rel', 'media', 'type', 'as'])
reflect(HTMLLinkElement, ['href'], 'address')

const HTMLStyleElement = tags('HTMLStyleElement', ['style'], HTMLElement, {
  get sheet() {
    if (!this[CONNECTED] && !this[PARENT]) return null
    if (!this._sheet) {
      this._sheet = new CSSStyleSheet()
      this._sheet.ownerNode = this
    }
    this._sheet._syncFromNode()
    return this._sheet
  },
})
reflect(HTMLStyleElement, ['media', 'type'])

const HTMLFormElement = tags('HTMLFormElement', ['form'], HTMLElement, {
  get elements() { return this.querySelectorAll('input, select, textarea, button') },
  get length() { return this.elements.length },
  submit() { flush(); native.send(this[ID], 0) },
  requestSubmit(by) { submit(this, by ?? null) },
  reset() { dispatch(this, new Event('reset', {bubbles: true, cancelable: true})) },
  checkValidity() { return true },
  reportValidity() { return true },
})
reflect(HTMLFormElement, ['action', 'method', 'name', 'target', 'enctype'])

// What the parts of a form share
const field = {
  get form() { return this.closest('form') },
  get labels() { return this.id ? document.querySelectorAll(`label[for="${CSS.escape(this.id)}"]`) : new NodeList() },
  get validity() { return {valid: true} },
  get validationMessage() { return '' },
  get willValidate() { return false },
  checkValidity() { return true },
  reportValidity() { return true },
  setCustomValidity() {},
  select() {},
  setSelectionRange() {},
}

const HTMLInputElement = tags('HTMLInputElement', ['input'], HTMLElement, field)
Object.defineProperties(HTMLInputElement.prototype, Object.getOwnPropertyDescriptors({
  get type() { return (this.getAttribute('type') || 'text').toLowerCase() },
  set type(v) { this.setAttribute('type', String(v)) },
  get value() { return this.getAttribute('value') ?? (/^(checkbox|radio)$/.test(this.type) ? 'on' : '') },
  set value(v) { this.setAttribute('value', v == null ? '' : String(v)) },
  get valueAsNumber() { return this.value === '' ? NaN : Number(this.value) },
  set valueAsNumber(v) { this.value = String(v) },
  get defaultValue() { return this.getAttribute('value') ?? '' },
  set defaultValue(v) { this.setAttribute('value', v == null ? '' : String(v)) },
  get defaultChecked() { return this.hasAttribute('checked') },
  set defaultChecked(v) { v ? this.setAttribute('checked', '') : this.removeAttribute('checked') },
}))
reflect(HTMLInputElement, ['name', 'placeholder', 'min', 'max', 'step', 'pattern', 'accept', ['autocomplete', 'autocomplete']])
reflect(HTMLInputElement, ['checked', 'disabled', 'required', 'multiple', ['readOnly', 'readonly'], 'autofocus'], 'flag')
reflect(HTMLInputElement, [['maxLength', 'maxlength'], ['minLength', 'minlength'], 'size'], 'number')
const nativeInputValueSet = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set
const nativeCheckedGet = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'checked').get
const nativeCheckedSet = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'checked').set

const HTMLButtonElement = tags('HTMLButtonElement', ['button'], HTMLElement, field)
Object.defineProperty(HTMLButtonElement.prototype, 'type', {configurable: true, get() { return (this.getAttribute('type') || 'submit').toLowerCase() }, set(v) { this.setAttribute('type', String(v)) }})
reflect(HTMLButtonElement, ['name', 'value'])
reflect(HTMLButtonElement, ['disabled', 'autofocus'], 'flag')

const HTMLTextAreaElement = tags('HTMLTextAreaElement', ['textarea'], HTMLElement, field)
Object.defineProperties(HTMLTextAreaElement.prototype, Object.getOwnPropertyDescriptors({
  get type() { return 'textarea' },
  get value() { return this.textContent },
  set value(v) { this.textContent = v == null ? '' : String(v) },
  get defaultValue() { return this.textContent },
  set defaultValue(v) { this.textContent = v == null ? '' : String(v) },
}))
const nativeTextAreaValueSet = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set
reflect(HTMLTextAreaElement, ['name', 'placeholder'])
reflect(HTMLTextAreaElement, ['disabled', 'required', ['readOnly', 'readonly']], 'flag')
reflect(HTMLTextAreaElement, ['rows', 'cols'], 'number')

const HTMLOptionElement = tags('HTMLOptionElement', ['option'], HTMLElement, {
  get value() { return this.getAttribute('value') ?? this.textContent.trim() },
  set value(v) { this.setAttribute('value', String(v)) },
  get text() { return this.textContent.trim() },
  set text(v) { this.textContent = v },
  get index() { const s = this.closest('select'); return s ? s.options.indexOf(this) : 0 },
})
reflect(HTMLOptionElement, ['label'])
reflect(HTMLOptionElement, ['selected', 'disabled'], 'flag')
tags('HTMLOptGroupElement', ['optgroup'])

const HTMLSelectElement = tags('HTMLSelectElement', ['select'], HTMLElement, field)
Object.defineProperties(HTMLSelectElement.prototype, Object.getOwnPropertyDescriptors({
  get type() { return this.multiple ? 'select-multiple' : 'select-one' },
  get options() { return this.querySelectorAll('option') },
  get length() { return this.options.length },
  get selectedOptions() { const all = this.options, chosen = all.filter(o => o.selected); return chosen.length || this.multiple ? chosen : all.slice(0, 1) },
  get selectedIndex() { const all = this.options, i = all.findIndex(o => o.selected); return i >= 0 ? i : all.length && !this.multiple ? 0 : -1 },
  set selectedIndex(i) { this.options.forEach((o, j) => { o.selected = j === Number(i) }) },
  get value() { const o = this.selectedOptions[0]; return o ? o.value : '' },
  set value(v) { let done = false; for (const o of this.options) { o.selected = !done && o.value === String(v); done = done || o.selected } },
  add(option, before = null) { this.insertBefore(option, typeof before === 'number' ? this.options[before] ?? null : before) },
}))
reflect(HTMLSelectElement, ['name'])
reflect(HTMLSelectElement, ['disabled', 'required', 'multiple'], 'flag')

const HTMLLabelElement = tags('HTMLLabelElement', ['label'], HTMLElement, {
  get control() { const id = this.getAttribute('for'); return id ? document.getElementById(id) : this.querySelector('input, select, textarea, button') },
  get form() { return this.closest('form') },
})
reflect(HTMLLabelElement, [['htmlFor', 'for']])

tags('HTMLCanvasElement', ['canvas'], HTMLElement, {
  getContext() { return null },
  toDataURL() { return 'data:,' },
})
reflect(classes.canvas, ['width', 'height'], 'number')

tags('HTMLTemplateElement', ['template'], HTMLElement, {
  // What's in a <template> is a fragment that's kept apart from the page
  get content() {
    if (!this[CONTENT]) {
      const f = makeNode(11, '', '')
      this[CONTENT] = f
      emit2(OP_SET_CONTENT, this[ID], f[ID])
    }
    return this[CONTENT]
  },
  get innerHTML() { flush(); return native.html(this.content[ID]) },
  set innerHTML(v) {
    const f = this.content
    refill(f, () => {
      flush()
      clearChildrenJS(f)
      const snap = native.setHTML(f[ID], v == null ? '' : String(v))
      hydrate(snap[0], snap[1], f)
    })
  },
})

tags('HTMLDetailsElement', ['details'])
reflect(classes.details, ['open'], 'flag')
tags('HTMLDialogElement', ['dialog'], HTMLElement, {
  show() { this.open = true },
  showModal() { this.open = true },
  close() { if (this.open) { this.open = false; dispatch(this, new Event('close')) } },
})
reflect(classes.dialog, ['open'], 'flag')

// --- the document -------------------------------------------------------------------------

let focused = null
let state = 'loading'
let running = null

// The mouse to itself: a script asks for it with `requestPointerLock`, as a game asks to turn its view with the mouse.
// Until the script lets it go (`document.exitPointerLock`), or Julia takes it back (as Esc does), each event of the mouse
// goes to that element, and none is over any other. Julia hides the pointer, and a `mousemove` says only how far the
// mouse moved. The page hears `pointerlockchange` after each change, as a browser tells it.
let locked = null
const holder = () => locked && locked.isConnected ? locked : (locked = null)
function lock(target) {
  if (holder() === target) return
  locked = target
  microtask(() => dispatch(document, new Event('pointerlockchange', {bubbles: true})))
}
function unlock() {
  if (!locked) return
  locked = null
  microtask(() => dispatch(document, new Event('pointerlockchange', {bubbles: true})))
}
// The events that go to the element that has the mouse to itself, and the ones that it has none of then
const MOUSING = /^(mouse|pointer|wheel|click|dblclick|contextmenu)/, CROSSING = /^(mouse|pointer)(over|out|enter|leave)$/
const captured = new Map()      // pointerId -> Element holding pointer capture

class Document extends Node {
  get nodeType() { return 9 }
  get nodeName() { return '#document' }
  get parentNode() { return null }
  get parentElement() { return null }
  get childNodes() { return NodeList.of(this.documentElement) }
  get firstChild() { return this.documentElement }
  get lastChild() { return this.documentElement }
  get nextSibling() { return null }
  get previousSibling() { return null }
  get textContent() { return null }
  set textContent(v) {}
  get ownerDocument() { return null }
  get isConnected() { return this === document }
  hasChildNodes() { return !!this.documentElement }
  contains(other) { return other === this || (this === document ? (other instanceof Node && other.isConnected) : !!(this.documentElement && this.documentElement.contains(other))) }
  cloneNode() { throw wrong('NotSupportedError', 'A document can not be copied here.') }
  removeChild() { throw wrong('NotSupportedError', 'The <html> element can not be taken out of the page.') }

  get documentElement() { return this === document ? rootEl : this[FIRST] }
  get head() { const r = this.documentElement; if (!r) return null; for (let c = r[FIRST]; c; c = c[NEXT]) if (c.nodeType === 1 && c[TAG] === 'head') return c; return null }
  get body() { const r = this.documentElement; if (!r) return null; for (let c = r[FIRST]; c; c = c[NEXT]) if (c.nodeType === 1 && (c[TAG] === 'body' || c[TAG] === 'frameset')) return c; return null }
  set body(v) { const old = this.body; old ? this.documentElement.replaceChild(v, old) : this.documentElement.appendChild(v) }
  get scrollingElement() { return this.documentElement }
  get title() { const t = this.querySelector('title'); return t ? t.textContent.trim().replace(/\s+/g, ' ') : '' }
  set title(v) {
    let t = this.querySelector('title')
    if (!t && this.head) t = this.head.appendChild(this.createElement('title'))
    if (t) t.textContent = String(v)
  }
  get readyState() { return state }
  get currentScript() { return running }
  get activeElement() { return focused && focused.isConnected ? focused : this.body }
  get defaultView() { return this === document ? global : null }
  get location() { return this === document ? location : null }
  set location(v) { location.href = v }
  get URL() { return location.href }
  get documentURI() { return location.href }
  get baseURI() { return native.resolve('') }
  get domain() { return location.hostname }
  get referrer() { return '' }
  get cookie() { return '' }
  set cookie(v) {}
  get characterSet() { return 'UTF-8' }
  get charset() { return 'UTF-8' }
  get contentType() { return 'text/html' }
  get compatMode() { return QUIRKS ? 'BackCompat' : 'CSS1Compat' }
  get doctype() { return null }
  get hidden() { return false }
  get visibilityState() { return 'visible' }
  get fullscreenElement() { return null }
  get pointerLockElement() { return holder() }
  get designMode() { return 'off' }
  get dir() { return rootEl.dir }
  get styleSheets() {
    const out = []
    for (const el of this.querySelectorAll('style, link[rel~="stylesheet"]')) {
      const sh = el.sheet
      if (sh) out.push(sh)
    }
    return out
  }
  get adoptedStyleSheets() { return adoptions }
  set adoptedStyleSheets(v) { adoptions = taking([...v]); adopted() }
  get fonts() { return fonts }
  get implementation() { return {hasFeature: () => true, createHTMLDocument: title => spare(title)} }
  get forms() { return this.querySelectorAll('form') }
  get images() { return this.querySelectorAll('img') }
  get links() { return this.querySelectorAll('a[href], area[href]') }
  get scripts() { return this.querySelectorAll('script') }
  get embeds() { return this.querySelectorAll('embed') }
  hasFocus() { return true }

  getElementById(id) {
    id = String(id)
    if (!id) return null
    if (this !== document) return this.documentElement ? this.documentElement.querySelector('#' + CSS.escape(id)) : null
    const cur = idMap.get(id)
    if (!cur) return null
    if (!(cur instanceof Set)) return cur
    let first = null
    for (const el of cur) if (!first || treeOrder(el, first) < 0) first = el
    return first
  }
  getElementsByTagName(tag) { return this.documentElement ? collectByTag(this.documentElement, String(tag).toLowerCase(), true, new NodeList()) : new NodeList() }
  getElementsByClassName(names) {
    const words = String(names).split(/\s+/).filter(Boolean)
    return words.length && this.documentElement ? collectByClass(this.documentElement, words, new NodeList()) : new NodeList()
  }
  getElementsByName(name) { return this.querySelectorAll(`[name="${CSS.escape(String(name))}"]`) }
  elementFromPoint(x, y) { flush(); return wrap(native.hit(Number(x), Number(y) + native.scroll())) }
  elementsFromPoint(x, y) { const all = []; for (let e = this.elementFromPoint(x, y); e; e = e.parentElement) all.push(e); return all }

  createElement(tag) { return makeNode(1, String(tag).toLowerCase(), '') }
  createElementNS(ns, tag) { return makeNode(1, String(tag).replace(/^.*:/, '').toLowerCase(), '') }
  createTextNode(data) { return new Text(String(data)) }
  createComment(data) { return new Comment(String(data)) }
  createDocumentFragment() { return new DocumentFragment() }
  createEvent(kind) {
    const C = {customevent: CustomEvent, mouseevent: MouseEvent, mouseevents: MouseEvent, keyboardevent: KeyboardEvent, uievent: UIEvent, uievents: UIEvent}[String(kind).toLowerCase()] || Event
    return new C('')
  }
  createRange() { return new Range() }
  createTreeWalker(root, show = 0xffffffff, filter = null) { return new TreeWalker(root, show, filter) }
  createNodeIterator(root, show = 0xffffffff, filter = null) { return new TreeWalker(root, show, filter) }
  importNode(n, deep = false) { return n.cloneNode(deep) }
  adoptNode(n) { return n }
  getSelection() { return selection }
  execCommand() { return false }
  queryCommandSupported() { return false }
  write() { native.log('warn', 'document.write does nothing here: the page is read before its scripts run') }
  writeln() { this.write() }
  open() { return this }
  close() {}
  exitFullscreen() { return Promise.resolve() }
  exitPointerLock() { unlock() }
  get timeline() { return documentTimeline }
  getAnimations() { return [...animations].filter(a => a.effect && a.effect.target && a.effect.target.isConnected) }
}
parental(Document.prototype)
handlers(Document.prototype)

// A document that's no page, which a script makes to read HTML in. Its elements are the page's own kind, in a tree apart.
function spare(title) {
  const html = document.createElement('html'), head = html.appendChild(document.createElement('head')), body = html.appendChild(document.createElement('body'))
  if (title !== undefined) head.appendChild(document.createElement('title')).textContent = String(title)
  const made = {
    nodeType: 9, nodeName: '#document', documentElement: html, head, body, defaultView: null, location: null, implementation: document.implementation,
    get title() { const t = head.querySelector('title'); return t ? t.textContent : '' },
    getElementById: id => html.querySelector('#' + CSS.escape(String(id))),
    addEventListener() {}, removeEventListener() {},
  }
  for (const name of ['createElement', 'createElementNS', 'createTextNode', 'createComment', 'createDocumentFragment', 'createEvent', 'createRange', 'importNode', 'adoptNode']) {
    made[name] = (...args) => document[name](...args)
  }
  for (const name of ['querySelector', 'querySelectorAll', 'getElementsByTagName', 'getElementsByClassName']) made[name] = (...args) => html[name](...args)
  return made
}

// The nodes under one node, one after the other
class TreeWalker {
  constructor(root, show, filter) { this.root = root; this.whatToShow = show >>> 0; this.filter = filter; this.currentNode = root }
  #shown(n) {
    if (!((this.whatToShow >>> (n.nodeType - 1)) & 1)) return false
    if (!this.filter) return true
    return (typeof this.filter === 'function' ? this.filter(n) : this.filter.acceptNode(n)) === 1
  }
  #after(n) {
    if (n.firstChild) return n.firstChild
    for (; n && n !== this.root; n = n.parentNode) if (n.nextSibling) return n.nextSibling
    return null
  }
  nextNode() {
    for (let n = this.#after(this.currentNode); n; n = this.#after(n)) if (this.#shown(n)) return this.currentNode = n
    return null
  }
  parentNode() {
    for (let n = this.currentNode; n && n !== this.root; ) { n = n.parentNode; if (n && this.#shown(n)) return this.currentNode = n }
    return null
  }
  firstChild() { for (let n = this.currentNode.firstChild; n; n = n.nextSibling) if (this.#shown(n)) return this.currentNode = n; return null }
  nextSibling() { for (let n = this.currentNode.nextSibling; n; n = n.nextSibling) if (this.#shown(n)) return this.currentNode = n; return null }
}
const NodeFilter = {FILTER_ACCEPT: 1, FILTER_REJECT: 2, FILTER_SKIP: 3, SHOW_ALL: 0xffffffff, SHOW_ELEMENT: 1, SHOW_TEXT: 4, SHOW_COMMENT: 128}

// A part of the page between two places. Scripts use it mostly to turn HTML into nodes.
class Range {
  constructor() { this.startContainer = this.endContainer = this.commonAncestorContainer = document; this.startOffset = this.endOffset = 0; this.collapsed = true }
  setStart(n, at) { this.startContainer = n; this.startOffset = at }
  setEnd(n, at) { this.endContainer = n; this.endOffset = at }
  selectNode(n) { this.startContainer = this.endContainer = n.parentNode }
  selectNodeContents(n) { this.startContainer = this.endContainer = n }
  collapse() {}
  createContextualFragment(html) {
    const inside = this.startContainer instanceof Element ? this.startContainer : document.body
    flush()
    const snap = native.parse(inside[ID], String(html))
    return hydrate(snap[0], snap[1])
  }
  getBoundingClientRect() { return this.startContainer instanceof Element ? this.startContainer.getBoundingClientRect() : rectangle(0, 0, 0, 0) }
  getClientRects() { return [] }
  cloneRange() { return Object.assign(new Range(), this) }
  detach() {}
}

const selection = {rangeCount: 0, isCollapsed: true, anchorNode: null, focusNode: null, type: 'None', removeAllRanges() {}, addRange() {}, getRangeAt() { return new Range() },
  collapse() {}, toString() { return '' }}
const fonts = {ready: Promise.resolve(), status: 'loaded', load: () => Promise.resolve([]), check: () => true, addEventListener() {}, removeEventListener() {}, forEach() {}}

// --- scripts that watch the page ----------------------------------------------------------

class MutationObserver {
  #callback; #targets = []; #queue = []
  constructor(callback) { this.#callback = callback }
  observe(target, options = {}) {
    const attributes = options.attributes ?? (options.attributeFilter !== undefined || options.attributeOldValue !== undefined)
    const characterData = options.characterData ?? options.characterDataOldValue !== undefined
    this.#targets = this.#targets.filter(t => t.target !== target)
    this.#targets.push({target, childList: !!options.childList, attributes: !!attributes, characterData: !!characterData, subtree: !!options.subtree,
      attributeOldValue: !!options.attributeOldValue, characterDataOldValue: !!options.characterDataOldValue, attributeFilter: options.attributeFilter ?? null})
    observers.add(this)
  }
  disconnect() { this.#targets = []; this.#queue = []; observers.delete(this) }
  takeRecords() { const q = this.#queue; this.#queue = []; return q }
  [NOTE](target, type, details) {
    for (const t of this.#targets) {
      if (!t[type] || (t.target !== target && !(t.subtree && t.target.contains(target)))) continue
      if (type === 'attributes' && t.attributeFilter && !t.attributeFilter.includes(details.attributeName)) continue
      const old = type === 'attributes' ? t.attributeOldValue : type === 'characterData' ? t.characterDataOldValue : false
      if (!this.#queue.length) microtask(() => {
        const records = this.takeRecords()
        if (records.length) try { this.#callback.call(this, records, this) } catch (e) { report(e) }
      })
      this.#queue.push({type, target, addedNodes: NodeList.from(details.addedNodes ?? []), removedNodes: NodeList.from(details.removedNodes ?? []),
        previousSibling: details.previousSibling ?? null, nextSibling: details.nextSibling ?? null, attributeName: details.attributeName ?? null,
        attributeNamespace: null, oldValue: old ? details.oldValue ?? null : null})
      return
    }
  }
}

const intersectionObservers = new Set()
const resizeObservers = new Set()
let obsDomVersion = -1, obsScroll = NaN, obsW = -1, obsH = -1

function parseRootMargin(margin) {
  const parts = String(margin || '0px').trim().split(/\s+/).map(s => {
    const m = /^([+-]?(?:\d+\.?\d*|\.\d+))(px|%)?$/i.exec(s)
    return m ? [Number(m[1]), m[2] === '%'] : [0, false]
  })
  const [a = [0, false], b = a, c = a, d = b] = parts
  return [a, b, c, d]
}

function measureIntersection(obs, target) {
  const r = target.isConnected ? target.getBoundingClientRect() : rectangle(0, 0, 0, 0)
  let rb
  if (obs.root instanceof Element) {
    rb = obs.root.isConnected ? obs.root.getBoundingClientRect() : rectangle(0, 0, 0, 0)
  } else {
    const [w, h] = native.window()
    rb = rectangle(0, 0, w, h)
  }
  const m = parseRootMargin(obs.rootMargin)
  const pxm = ([v, pct], base) => pct ? v * base / 100 : v
  const rl = rb.left - pxm(m[3], rb.width), rt = rb.top - pxm(m[0], rb.height)
  const rr = rb.right + pxm(m[1], rb.width), rbot = rb.bottom + pxm(m[2], rb.height)
  const rootBounds = rectangle(rl, rt, Math.max(0, rr - rl), Math.max(0, rbot - rt))
  const ix1 = Math.max(r.left, rl), iy1 = Math.max(r.top, rt)
  const ix2 = Math.min(r.right, rr), iy2 = Math.min(r.bottom, rbot)
  const isIntersecting = target.isConnected && ix2 >= ix1 && iy2 >= iy1 && (r.width > 0 || r.height > 0 || (r.left >= rl && r.left <= rr && r.top >= rt && r.top <= rbot))
  const iw = isIntersecting ? Math.max(0, ix2 - ix1) : 0
  const ih = isIntersecting ? Math.max(0, iy2 - iy1) : 0
  const intersectionRect = rectangle(isIntersecting ? ix1 : 0, isIntersecting ? iy1 : 0, iw, ih)
  const area = r.width * r.height
  const intersectionRatio = !isIntersecting ? 0 : area > 0 ? Math.min(1, Math.max(0, (iw * ih) / area)) : 1
  return {target, isIntersecting, intersectionRatio, boundingClientRect: r, intersectionRect, rootBounds, time: native.now()}
}

class IntersectionObserver {
  #callback; #targets = new Map(); #pending = []
  constructor(callback, options = {}) {
    this.#callback = callback
    this.root = options.root ?? null
    this.rootMargin = options.rootMargin ?? '0px'
    this.thresholds = [].concat(options.threshold ?? 0).map(Number).sort((a, b) => a - b)
  }
  #bucket(isIntersecting, ratio) {
    if (!isIntersecting) return -1
    let b = 0
    for (const t of this.thresholds) if (ratio >= t) b++
    return b
  }
  _check(onlyNew = false) {
    if (!this.#targets.size) return
    const entries = []
    for (const [target, prev] of this.#targets) {
      if (onlyNew && prev !== null) continue
      if (!target.isConnected && prev && !prev.isIntersecting) continue
      const entry = measureIntersection(this, target)
      const bucket = this.#bucket(entry.isIntersecting, entry.intersectionRatio)
      if (!prev || prev.isIntersecting !== entry.isIntersecting || prev.bucket !== bucket) {
        this.#targets.set(target, {isIntersecting: entry.isIntersecting, bucket})
        entries.push(entry)
      }
    }
    if (entries.length) {
      try { this.#callback.call(this, entries, this) } catch (e) { report(e) }
    }
  }
  observe(target) {
    if (!(target instanceof Element) || this.#targets.has(target)) return
    this.#targets.set(target, null)
    intersectionObservers.add(this)
    setTimeout(() => this._check(true), 0)
  }
  unobserve(target) {
    this.#targets.delete(target)
    if (!this.#targets.size) intersectionObservers.delete(this)
  }
  disconnect() {
    this.#targets.clear()
    this.#pending.length = 0
    intersectionObservers.delete(this)
  }
  takeRecords() { const p = this.#pending; this.#pending = []; return p }
}

class ResizeObserver {
  #callback; #targets = new Map()
  constructor(callback) { this.#callback = callback }
  _check(onlyNew = false) {
    if (!this.#targets.size) return
    const entries = []
    for (const [target, prev] of this.#targets) {
      if (onlyNew && prev !== null) continue
      if (!target.isConnected) continue
      const r = target.getBoundingClientRect()
      if (!prev || prev.width !== r.width || prev.height !== r.height) {
        this.#targets.set(target, {width: r.width, height: r.height})
        const size = [{inlineSize: r.width, blockSize: r.height}]
        entries.push({target, contentRect: r, borderBoxSize: size, contentBoxSize: size, devicePixelContentBoxSize: size})
      }
    }
    if (entries.length) {
      try { this.#callback.call(this, entries, this) } catch (e) { report(e) }
    }
  }
  observe(target) {
    if (!(target instanceof Element) || this.#targets.has(target)) return
    this.#targets.set(target, null)
    resizeObservers.add(this)
    setTimeout(() => this._check(true), 0)
  }
  unobserve(target) {
    this.#targets.delete(target)
    if (!this.#targets.size) resizeObservers.delete(this)
  }
  disconnect() {
    this.#targets.clear()
    resizeObservers.delete(this)
  }
}

function checkObservers() {
  if (!resizeObservers.size && !intersectionObservers.size) return
  flush()
  const [w, h] = native.window(), sc = native.scroll()
  if (domVersion === obsDomVersion && sc === obsScroll && w === obsW && h === obsH) return
  obsDomVersion = domVersion; obsScroll = sc; obsW = w; obsH = h
  for (const obs of [...resizeObservers]) obs._check(false)
  for (const obs of [...intersectionObservers]) obs._check(false)
}

// --- Web Animations API (Element.prototype.animate / getAnimations) -----------------------

const animations = new Set()
const animOwned = new WeakMap()
const animSaved = new WeakMap()
let animApplying = 0

function animWrite(anim, target, prop, val) {
  let owned = animOwned.get(target)
  if (!owned) animOwned.set(target, owned = new Map())
  let saved = animSaved.get(target)
  if (!saved) animSaved.set(target, saved = new Map())
  if (!owned.has(prop)) {
    const cur = target.style.getPropertyValue(prop)
    const prio = target.style.getPropertyPriority(prop)
    saved.set(prop, cur !== '' ? [cur, prio === 'important'] : null)
  }
  owned.set(prop, anim)
  animApplying++
  try { target.style.setProperty(prop, val) } finally { animApplying-- }
}

function animRelease(anim, target, props) {
  const owned = animOwned.get(target)
  const saved = animSaved.get(target)
  if (!owned) return
  animApplying++
  try {
    for (const p of props) {
      if (owned.get(p) !== anim) continue
      owned.delete(p)
      const prev = saved ? saved.get(p) : null
      if (saved) saved.delete(p)
      if (prev) target.style.setProperty(p, prev[0], prev[1] ? 'important' : '')
      else target.style.removeProperty(p)
    }
    if (!owned.size) { animOwned.delete(target); animSaved.delete(target) }
  } finally { animApplying-- }
}

function cubicBezier(x1, y1, x2, y2) {
  const cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx
  const cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by
  const sx = t => ((ax * t + bx) * t + cx) * t
  const sy = t => ((ay * t + by) * t + cy) * t
  const dx = t => (3 * ax * t + 2 * bx) * t + cx
  return x => {
    if (x <= 0) return 0
    if (x >= 1) return 1
    let t = x
    for (let i = 0; i < 6; i++) {
      const err = sx(t) - x
      if (Math.abs(err) < 1e-5) break
      const d = dx(t)
      if (Math.abs(d) < 1e-6) break
      t -= err / d
    }
    return sy(Math.max(0, Math.min(1, t)))
  }
}

function parseEasing(expr) {
  const s = String(expr || 'linear').trim().toLowerCase()
  if (s === 'linear') return t => t
  if (s === 'ease') return cubicBezier(0.25, 0.1, 0.25, 1)
  if (s === 'ease-in') return cubicBezier(0.42, 0, 1, 1)
  if (s === 'ease-out') return cubicBezier(0, 0, 0.58, 1)
  if (s === 'ease-in-out') return cubicBezier(0.42, 0, 0.58, 1)
  const cb = /^cubic-bezier\(\s*([^,]+),\s*([^,]+),\s*([^,]+),\s*([^)]+)\s*\)$/.exec(s)
  if (cb) return cubicBezier(Number(cb[1]), Number(cb[2]), Number(cb[3]), Number(cb[4]))
  const lin = /^linear\((.+)\)$/.exec(s)
  if (lin) {
    const pts = lin[1].split(',').map(part => {
      const toks = part.trim().split(/\s+/)
      return [Number(toks[0]), toks[1] && toks[1].endsWith('%') ? parseFloat(toks[1]) / 100 : null]
    })
    if (pts.length >= 2) {
      if (pts[0][1] === null) pts[0][1] = 0
      if (pts[pts.length - 1][1] === null) pts[pts.length - 1][1] = 1
      for (let i = 1; i < pts.length - 1; i++) {
        if (pts[i][1] === null) {
          let j = i + 1
          while (j < pts.length && pts[j][1] === null) j++
          const start = pts[i - 1][1], end = pts[j][1], span = j - (i - 1)
          for (let k = i; k < j; k++) pts[k][1] = start + ((end - start) * (k - (i - 1))) / span
        }
      }
      return t => {
        if (t <= pts[0][1]) return pts[0][0]
        if (t >= pts[pts.length - 1][1]) return pts[pts.length - 1][0]
        for (let i = 1; i < pts.length; i++) {
          if (t <= pts[i][1]) {
            const d = pts[i][1] - pts[i - 1][1]
            const f = d > 0 ? (t - pts[i - 1][1]) / d : 1
            return pts[i - 1][0] + (pts[i][0] - pts[i - 1][0]) * f
          }
        }
        return pts[pts.length - 1][0]
      }
    }
  }
  const st = /^steps\(\s*(\d+)(?:\s*,\s*([a-z-]+))?\s*\)$/.exec(s)
  if (st) {
    const n = Math.max(1, Number(st[1])), dir = st[2] || 'end'
    return t => {
      if (t <= 0) return 0
      if (t >= 1) return 1
      return dir.includes('start') ? Math.ceil(t * n) / n : Math.floor(t * n) / n
    }
  }
  return t => t
}

function normalizeKeyframes(kf) {
  if (!kf) return []
  const meta = new Set(['offset', 'easing', 'composite'])
  if (Array.isArray(kf)) {
    const n = kf.length
    return kf.map((frame, i) => {
      const out = {offset: frame.offset != null ? Number(frame.offset) : n === 1 ? 1 : i / (n - 1), easing: frame.easing || null, props: {}}
      for (const k of Object.keys(frame)) if (!meta.has(k) && frame[k] !== undefined) out.props[dashed(k)] = String(frame[k])
      return out
    }).sort((a, b) => a.offset - b.offset)
  }
  // Property-indexed keyframes: {opacity: [0, 1], transform: ['scale(0.9)', 'scale(1)']}
  const byOffset = new Map()
  const add = (off, prop, val) => {
    const key = Math.round(off * 1e6) / 1e6
    let entry = byOffset.get(key)
    if (!entry) byOffset.set(key, entry = {offset: off, easing: null, props: {}})
    entry.props[prop] = String(val)
  }
  const offsets = Array.isArray(kf.offset) ? kf.offset.map(Number) : null
  for (const k of Object.keys(kf)) {
    if (meta.has(k)) continue
    const v = kf[k]
    if (v === undefined) continue
    const arr = Array.isArray(v) ? v : [v]
    const prop = dashed(k)
    for (let i = 0; i < arr.length; i++) {
      const off = offsets && offsets[i] != null ? offsets[i] : arr.length === 1 ? 1 : i / (arr.length - 1)
      add(off, prop, arr[i])
    }
  }
  return [...byOffset.values()].sort((a, b) => a.offset - b.offset)
}

const NUM_RE = /[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?/gi
function interpolateValue(a, b, p) {
  if (p <= 0) return a
  if (p >= 1) return b
  if (a === b) return b
  const na = Number(a), nb = Number(b)
  if (!Number.isNaN(na) && !Number.isNaN(nb) && a.trim() !== '' && b.trim() !== '') {
    return String(Math.round((na + (nb - na) * p) * 1e5) / 1e5)
  }
  // Interpolate matching numeric tokens when non-numeric template matches (handles lengths, transforms, rgb/rgba)
  const ta = a.replace(NUM_RE, '#'), tb = b.replace(NUM_RE, '#')
  if (ta === tb) {
    const numsA = a.match(NUM_RE), numsB = b.match(NUM_RE)
    if (numsA && numsB && numsA.length === numsB.length) {
      let i = 0
      return a.replace(NUM_RE, () => {
        const va = Number(numsA[i]), vb = Number(numsB[i++])
        return String(Math.round((va + (vb - va) * p) * 1e4) / 1e4)
      })
    }
  }
  return p < 0.5 ? a : b
}

class DocumentTimeline {
  constructor(opts = {}) { this._origin = Number(opts && opts.originTime != null ? opts.originTime : 0) || 0 }
  get currentTime() { return native.now() - this._origin }
}
const documentTimeline = new DocumentTimeline()

function normalizeTiming(options) {
  const opts = typeof options === 'number' ? {duration: options} : (options || {})
  return {
    duration: opts.duration === 'auto' ? 0 : (Number(opts.duration ?? 0) || 0),
    delay: Number(opts.delay ?? 0) || 0,
    endDelay: Number(opts.endDelay ?? 0) || 0,
    iterations: opts.iterations === undefined ? 1 : Number(opts.iterations),
    direction: opts.direction || 'normal',
    fill: opts.fill || 'none',
    easing: opts.easing || 'linear',
    iterationStart: Number(opts.iterationStart ?? 0) || 0,
  }
}

class KeyframeEffect {
  constructor(target, keyframes, options = {}) {
    if (target instanceof KeyframeEffect) {
      this.target = target.target
      this.pseudoElement = target.pseudoElement
      this.composite = target.composite
      this.iterationComposite = target.iterationComposite
      this._timing = Object.assign({}, target._timing)
      this._ease = target._ease
      this._frames = target._frames.map(f => ({offset: f.offset, easing: f.easing, props: Object.assign({}, f.props)}))
    } else {
      const opts = typeof options === 'number' ? {duration: options} : (options || {})
      this.target = target ?? null
      this.pseudoElement = opts.pseudoElement ?? null
      this.composite = opts.composite ?? 'replace'
      this.iterationComposite = opts.iterationComposite ?? 'replace'
      this._timing = normalizeTiming(opts)
      this._ease = parseEasing(this._timing.easing)
      this._frames = normalizeKeyframes(keyframes)
    }
    this._anim = null
  }
  getKeyframes() {
    return this._frames.map(f => Object.assign({offset: f.offset, computedOffset: f.offset, easing: f.easing || 'linear', composite: this.composite}, f.props))
  }
  setKeyframes(keyframes) {
    this._frames = normalizeKeyframes(keyframes)
  }
  getTiming() { return Object.assign({}, this._timing) }
  updateTiming(u = {}) {
    if (!u) return
    const t = this._timing
    if (u.duration !== undefined) t.duration = u.duration === 'auto' ? 0 : (Number(u.duration) || 0)
    if (u.delay !== undefined) t.delay = Number(u.delay) || 0
    if (u.endDelay !== undefined) t.endDelay = Number(u.endDelay) || 0
    if (u.iterations !== undefined) t.iterations = Number(u.iterations)
    if (u.direction !== undefined) t.direction = u.direction || 'normal'
    if (u.fill !== undefined) t.fill = u.fill || 'none'
    if (u.easing !== undefined) { t.easing = u.easing || 'linear'; this._ease = parseEasing(t.easing) }
    if (u.iterationStart !== undefined) t.iterationStart = Number(u.iterationStart) || 0
  }
  getComputedTiming() {
    const t = this._timing
    const active = t.iterations === Infinity ? Infinity : t.duration * t.iterations
    const endTime = active === Infinity ? Infinity : t.delay + active + t.endDelay
    const ct = this._anim ? this._anim.currentTime : null
    let progress = null, currentIteration = null
    if (ct !== null) {
      if (ct < t.delay) {
        progress = (t.fill === 'backwards' || t.fill === 'both') ? 0 : null
        currentIteration = progress !== null ? 0 : null
      } else if (t.duration <= 0 || (active !== Infinity && ct >= t.delay + active)) {
        progress = (t.fill === 'forwards' || t.fill === 'both' || ct === t.delay + active) ? 1 : null
        currentIteration = progress !== null ? Math.max(0, Math.ceil(t.iterations) - 1) : null
      } else {
        const elapsed = ct - t.delay
        currentIteration = Math.floor(elapsed / t.duration)
        let frac = (elapsed % t.duration) / t.duration
        if (t.direction === 'reverse' || (t.direction === 'alternate' && currentIteration % 2 === 1) || (t.direction === 'alternate-reverse' && currentIteration % 2 === 0)) {
          frac = 1 - frac
        }
        progress = this._ease(Math.max(0, Math.min(1, frac)))
      }
    }
    return Object.assign({}, t, {activeDuration: active, endTime, localTime: ct, progress, currentIteration})
  }
}

class Animation extends EventTarget {
  #applied = new Set(); #finished = null; #resFin = null; #rejFin = null; #settled = false
  #startTime = null; #currentTime = 0
  constructor(effect = null, timeline = documentTimeline) {
    super()
    this.effect = effect ?? null
    if (this.effect) this.effect._anim = this
    this.timeline = timeline === undefined ? documentTimeline : timeline
    this.id = ''
    this.playbackRate = 1
    this.playState = 'idle'
    this.pending = false
    this.ready = Promise.resolve(this)
  }
  get finished() {
    if (!this.#finished) {
      this.#finished = new Promise((ok, no) => { this.#resFin = ok; this.#rejFin = no })
      if (this.playState === 'finished') { this.#settled = true; this.#resFin(this) }
    }
    return this.#finished
  }
  get startTime() { return this.#startTime }
  set startTime(v) { this.#startTime = v == null ? null : Number(v) }
  get currentTime() {
    if (this.playState === 'running' && this.#startTime !== null) {
      const now = this.timeline && this.timeline.currentTime != null ? this.timeline.currentTime : native.now()
      return (now - this.#startTime) * this.playbackRate
    }
    return this.#currentTime
  }
  set currentTime(v) {
    this.#currentTime = v == null ? 0 : (Number(v) || 0)
    if (this.playState === 'running') {
      const now = this.timeline && this.timeline.currentTime != null ? this.timeline.currentTime : native.now()
      this.#startTime = now - this.#currentTime / (this.playbackRate || 1)
    }
    this._apply(this.#currentTime)
  }
  #timing() { return this.effect ? this.effect._timing : {duration: 0, delay: 0, endDelay: 0, iterations: 1, direction: 'normal', fill: 'none', easing: 'linear', iterationStart: 0} }
  #activeDuration() { const t = this.#timing(); return t.iterations === Infinity ? Infinity : t.duration * t.iterations }
  _apply(localTime) {
    const eff = this.effect
    if (!eff || !eff.target || eff.pseudoElement || !eff._frames.length) return
    const target = eff.target, t = eff._timing, dur = t.duration, active = this.#activeDuration()
    let raw
    if (localTime < t.delay) {
      if (t.fill !== 'backwards' && t.fill !== 'both') return
      raw = 0
    } else if (dur <= 0 || (active !== Infinity && localTime >= t.delay + active)) {
      raw = 1
    } else {
      const elapsed = localTime - t.delay
      const iter = Math.floor(elapsed / dur)
      let frac = (elapsed % dur) / dur
      if (t.direction === 'reverse' || (t.direction === 'alternate' && iter % 2 === 1) || (t.direction === 'alternate-reverse' && iter % 2 === 0)) {
        frac = 1 - frac
      }
      raw = frac
    }
    const eased = eff._ease(Math.max(0, Math.min(1, raw)))
    const frames = eff._frames
    let a = frames[0], b = frames[frames.length - 1]
    for (let i = 0; i < frames.length - 1; i++) {
      if (eased >= frames[i].offset && eased <= frames[i + 1].offset) { a = frames[i]; b = frames[i + 1]; break }
    }
    const span = b.offset - a.offset
    const seg = span > 0 ? Math.max(0, Math.min(1, (eased - a.offset) / span)) : (eased >= b.offset ? 1 : 0)
    const keys = new Set([...Object.keys(a.props), ...Object.keys(b.props)])
    for (const prop of keys) {
      const va = a.props[prop] ?? b.props[prop], vb = b.props[prop] ?? a.props[prop]
      const val = interpolateValue(va, vb, seg)
      animWrite(this, target, prop, val)
      this.#applied.add(prop)
    }
  }
  _step(now) {
    if (this.playState !== 'running') return
    const tnow = this.timeline && this.timeline.currentTime != null ? this.timeline.currentTime : now
    const ct = this.#startTime === null ? 0 : (tnow - this.#startTime) * this.playbackRate
    this.#currentTime = ct
    const t = this.#timing()
    const end = t.delay + this.#activeDuration() + t.endDelay
    this._apply(ct)
    if (end !== Infinity && ((this.playbackRate >= 0 && ct >= end) || (this.playbackRate < 0 && ct <= 0))) {
      this.finish()
    }
  }
  play() {
    if (this.playState === 'finished' || this.playState === 'idle') {
      if (this.playState === 'finished') this.#currentTime = 0
      if (this.#settled) { this.#finished = null; this.#resFin = null; this.#rejFin = null; this.#settled = false }
    }
    this.playState = 'running'
    const now = this.timeline && this.timeline.currentTime != null ? this.timeline.currentTime : native.now()
    this.#startTime = now - this.#currentTime / (this.playbackRate || 1)
    animations.add(this)
    this._apply(this.#currentTime)
    const t = this.#timing()
    if (t.duration <= 0 && t.delay <= 0 && t.iterations !== Infinity) {
      microtask(() => { if (this.playState === 'running') this.finish() })
    }
  }
  pause() {
    if (this.playState === 'running') this.#currentTime = this.currentTime
    this.playState = 'paused'
    this.#startTime = null
  }
  finish() {
    const t = this.#timing()
    const end = t.delay + (this.#activeDuration() === Infinity ? t.duration : this.#activeDuration())
    this.#currentTime = this.playbackRate < 0 ? 0 : end
    this.#startTime = null
    this.playState = 'finished'
    this._apply(this.#currentTime)
    if (t.fill !== 'forwards' && t.fill !== 'both') {
      const target = this.effect && this.effect.target
      if (target && !this.effect.pseudoElement) animRelease(this, target, this.#applied)
      this.#applied.clear()
      animations.delete(this)
    }
    if (!this.#settled) {
      this.#settled = true
      if (this.#resFin) this.#resFin(this)
    }
    dispatch(this, new Event('finish'))
  }
  cancel() {
    const wasActive = this.playState !== 'idle'
    this.playState = 'idle'
    this.#startTime = null
    this.#currentTime = 0
    animations.delete(this)
    const target = this.effect && this.effect.target
    if (target && !this.effect.pseudoElement) animRelease(this, target, this.#applied)
    this.#applied.clear()
    if (!this.#settled) {
      this.#settled = true
      if (this.#rejFin) this.#rejFin(wrong('AbortError', 'The animation was aborted.'))
    }
    if (wasActive) dispatch(this, new Event('cancel'))
  }
  reverse() { this.playbackRate = -this.playbackRate; this.play() }
  commitStyles() {
    this._apply(this.currentTime)
    const target = this.effect && this.effect.target
    if (target && !this.effect.pseudoElement) {
      const saved = animSaved.get(target)
      if (saved) {
        for (const p of this.#applied) {
          const cur = target.style.getPropertyValue(p)
          const prio = target.style.getPropertyPriority(p)
          saved.set(p, cur !== '' ? [cur, prio === 'important'] : null)
        }
      }
    }
  }
  persist() {}
  updatePlaybackRate(r) {
    if (this.playState === 'running') this.#currentTime = this.currentTime
    this.playbackRate = Number(r)
    if (this.playState === 'running') {
      const now = this.timeline && this.timeline.currentTime != null ? this.timeline.currentTime : native.now()
      this.#startTime = now - this.#currentTime / (this.playbackRate || 1)
    }
  }
}
handlers(Animation.prototype, ['finish', 'cancel', 'remove'])

class CSSAnimation extends Animation {
  constructor(effect = null, timeline = documentTimeline, animationName = '') {
    super(effect, timeline)
    this.animationName = animationName
  }
}
class CSSTransition extends Animation {
  constructor(effect = null, timeline = documentTimeline, transitionProperty = '') {
    super(effect, timeline)
    this.transitionProperty = transitionProperty
  }
}

function animateElement(el, keyframes, options) {
  const opts = typeof options === 'number' ? {duration: options} : (options || {})
  const anim = new Animation(new KeyframeEffect(el, keyframes, opts), documentTimeline)
  if (opts.id != null) anim.id = String(opts.id)
  anim.play()
  return anim
}
function getElementAnimations(el, subtree = false) {
  const out = []
  for (const a of animations) {
    const t = a.effect && a.effect.target
    if (t === el || (subtree && t && el.contains(t))) out.push(a)
  }
  return out
}
function stepAnimations(now) {
  if (!animations.size) return
  for (const a of [...animations]) {
    if (a.playState === 'running') a._step(now)
  }
}

// --- timers -------------------------------------------------------------------------------

const timers = new Map()
let frames = []
let last = 0

function setTimeout(f, ms = 0, ...args) {
  timers.set(++last, {at: native.now() + Math.max(0, Number(ms) || 0), f, args, every: null})
  return last
}
function setInterval(f, ms = 0, ...args) {
  const every = Math.max(4, Number(ms) || 0)
  timers.set(++last, {at: native.now() + every, f, args, every})
  return last
}
function clearTimeout(id) { timers.delete(id); frames = frames.filter(fr => fr.id !== id) }
function requestAnimationFrame(f) { frames.push({id: ++last, f}); return last }

// A file that's on its way: `native.load` / `native.fetch` gives false for it. `ask` calls `then` once it has come, or with
// null when it can't be had. Each tick asks again for the files that were on their way.
let asks = []
function ask(address, then) {
  const got = native.load(address)
  if (got === false) asks.push([address, null, then])
  else try { then(got) } catch (e) { report(e) }
}
function askFetch(address, headers, then, method = 'GET', body = null) {
  const got = native.fetch(address, headers, method, body)
  if (got === false) asks.push([address, headers, then, method, body])
  else try { then(got) } catch (e) { report(e) }
}
function askImage(address, then) {
  const got = native.loadImage(address)
  if (got === false) asks.push([address, 'image', then])
  else microtask(() => { try { then(!!got) } catch (e) { report(e) } })
}

// How many ms from `now` the next timer is due, 0 when a script waits for the next frame, or -1 when nothing waits
function waiting(now) {
  if (frames.length) return 0
  for (const a of animations) if (a.playState === 'running' && a.effect.target && a.effect.target.isConnected) return 0
  let soonest = asks.length ? now + 50 : Infinity
  if (playingMedia.size) soonest = Math.min(soonest, now + 250)
  for (const t of timers.values()) soonest = Math.min(soonest, t.at)
  return soonest === Infinity ? -1 : Math.max(0, soonest - now)
}

// Run what's due at `now`: the scripts that wait for a frame, then the timers, in the order that they're due
function tick(now) {
  const asked = asks
  asks = []
  for (const [address, headers, then, method, body] of asked) {
    if (headers === 'image') askImage(address, then)
    else if (headers === 'media') {
      const el = method
      flush()
      const got = native.loadMedia(el[ID], address)
      if (got === false) asks.push([address, 'media', then, el])
      else try { then(got) } catch (e) { report(e) }
    }
    else if (headers !== null) askFetch(address, headers, then, method || 'GET', body ?? null)
    else ask(address, then)
  }
  stepMedia(now)
  stepAnimations(now)
  const waited = frames
  frames = []
  for (const {f} of waited) try { f(now) } catch (e) { report(e) }
  const due = [...timers].filter(([, t]) => t.at <= now).sort((a, b) => a[1].at - b[1].at || a[0] - b[0])
  for (const [id, t] of due) {
    if (!timers.has(id)) continue
    if (t.every == null) timers.delete(id)
    else t.at = Math.max(t.at + t.every, now)
    try { typeof t.f === 'function' ? t.f(...t.args) : (0, eval)(String(t.f)) } catch (e) { report(e) }
  }
  checkObservers()
  return waiting(native.now())
}

// --- addresses ----------------------------------------------------------------------------

class URLSearchParams {
  #pairs = []; #owner = null
  constructor(init = '', owner = null) {
    this.#owner = owner
    if (typeof init === 'string') {
      for (const piece of init.replace(/^\?/, '').split('&')) {
        if (!piece) continue
        const i = piece.indexOf('='), decode = s => { try { return decodeURIComponent(s.replace(/\+/g, ' ')) } catch (_) { return s } }
        this.#pairs.push(i < 0 ? [decode(piece), ''] : [decode(piece.slice(0, i)), decode(piece.slice(i + 1))])
      }
    } else if (init) {
      for (const [k, v] of typeof init[Symbol.iterator] === 'function' ? init : Object.entries(init)) this.#pairs.push([String(k), String(v)])
    }
  }
  #changed() { if (this.#owner) { const text = this.toString(); this.#owner.search = text ? '?' + text : '' } }
  get size() { return this.#pairs.length }
  get(name) { const p = this.#pairs.find(p => p[0] === name); return p ? p[1] : null }
  getAll(name) { return this.#pairs.filter(p => p[0] === name).map(p => p[1]) }
  has(name) { return this.#pairs.some(p => p[0] === name) }
  append(name, value) { this.#pairs.push([String(name), String(value)]); this.#changed() }
  set(name, value) {
    const i = this.#pairs.findIndex(p => p[0] === name)
    if (i < 0) this.#pairs.push([String(name), String(value)])
    else { this.#pairs[i][1] = String(value); this.#pairs = this.#pairs.filter((p, j) => j <= i || p[0] !== name) }
    this.#changed()
  }
  delete(name) { this.#pairs = this.#pairs.filter(p => p[0] !== name); this.#changed() }
  sort() { this.#pairs.sort((a, b) => a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0); this.#changed() }
  forEach(f, self) { for (const [k, v] of this.#pairs) f.call(self, v, k, this) }
  keys() { return this.#pairs.map(p => p[0]).values() }
  values() { return this.#pairs.map(p => p[1]).values() }
  entries() { return this.#pairs.map(p => [...p]).values() }
  [Symbol.iterator]() { return this.entries() }
  toString() { return this.#pairs.map(([k, v]) => encodeURIComponent(k).replace(/%20/g, '+') + '=' + encodeURIComponent(v).replace(/%20/g, '+')).join('&') }
}

const PARTS = /^([a-z][a-z0-9+.-]*:)?(?:\/\/([^\/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/i

class URL {
  #params = null; #pathname = ''; #search = ''; #hash = ''
  constructor(address, base) {
    address = String(address)
    const whole = /^[a-z][a-z0-9+.-]*:/i.test(address) ? address : base !== undefined ? native.join(String(base), address) : null
    const m = whole && PARTS.exec(whole)
    if (!m || !m[1]) throw new TypeError(`"${address}" cannot be parsed as a URL.`)
    this.protocol = m[1].toLowerCase()
    const at = (m[2] ?? '').lastIndexOf('@'), server = (m[2] ?? '').slice(at + 1), login = at < 0 ? '' : m[2].slice(0, at)
    const colon = server.lastIndexOf(':'), ported = colon >= 0 && /^\d*$/.test(server.slice(colon + 1))
    this.hostname = (ported ? server.slice(0, colon) : server).toLowerCase()
    this.port = ported ? server.slice(colon + 1) : ''
    this.username = login.split(':')[0]
    this.password = login.split(':')[1] ?? ''
    this.#pathname = m[3] || (m[2] !== undefined ? '/' : '')
    this.#search = m[4] && m[4] !== '?' ? m[4] : ''
    this.#hash = m[5] && m[5] !== '#' ? m[5] : ''
  }
  get pathname() { return this.#pathname }
  set pathname(v) { const s = String(v); this.#pathname = !s ? (this.host ? '/' : '') : (this.host && s[0] !== '/' ? '/' + s : s) }
  get search() { return this.#search }
  set search(v) { const s = String(v); this.#search = !s || s === '?' ? '' : (s[0] === '?' ? s : '?' + s) }
  get hash() { return this.#hash }
  set hash(v) { const s = String(v); this.#hash = !s || s === '#' ? '' : (s[0] === '#' ? s : '#' + s) }
  get host() { return this.port ? `${this.hostname}:${this.port}` : this.hostname }
  set host(v) { const [name, port = ''] = String(v).split(':'); this.hostname = name; this.port = port }
  get origin() { return /^(https?|ftp|wss?):$/.test(this.protocol) ? `${this.protocol}//${this.host}` : 'null' }
  get href() {
    const login = this.username ? this.username + (this.password ? ':' + this.password : '') + '@' : ''
    const server = this.host || this.protocol === 'file:' || login ? '//' + login + this.host : ''
    return this.protocol + server + this.#pathname + this.#search + this.#hash
  }
  set href(v) {
    const u = new URL(v)
    this.protocol = u.protocol; this.hostname = u.hostname; this.port = u.port
    this.username = u.username; this.password = u.password
    this.#pathname = u.pathname; this.#search = u.search; this.#hash = u.hash
    this.#params = null
  }
  get searchParams() { return this.#params || (this.#params = new URLSearchParams(this.#search, this)) }
  toString() { return this.href }
  toJSON() { return this.href }
  static canParse(address, base) { try { new URL(address, base); return true } catch (_) { return false } }
}

// Where the page is from. A script can read it. A script that sets it asks to go to another page: script.jl says where that leads.
// `pushedHref` tracks same-origin URL changes made via history.pushState / replaceState.
let pushedHref = null
const location = {
  get href() { return pushedHref || native.resolve('') || 'about:blank' },
  set href(v) { native.go(String(v)) },
  assign(v) { this.href = v },
  replace(v) { this.href = v },
  reload() { native.go(this.href) },
  toString() { return this.href },
}
for (const part of ['protocol', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin']) {
  Object.defineProperty(location, part, {enumerable: true, get() { try { return new URL(this.href)[part] } catch (_) { return '' } }, set(v) {}})
}

// --- asking for a file --------------------------------------------------------------------

class Headers {
  #all = new Map()
  constructor(init = {}) { for (const [k, v] of init instanceof Headers ? init.entries() : Array.isArray(init) ? init : Object.entries(init)) this.set(k, v) }
  get(name) { return this.#all.get(String(name).toLowerCase()) ?? null }
  set(name, value) { this.#all.set(String(name).toLowerCase(), String(value)) }
  append(name, value) { const old = this.get(name); this.set(name, old == null ? value : `${old}, ${value}`) }
  has(name) { return this.#all.has(String(name).toLowerCase()) }
  delete(name) { this.#all.delete(String(name).toLowerCase()) }
  forEach(f, self) { for (const [k, v] of this.#all) f.call(self, v, k, this) }
  keys() { return this.#all.keys() }
  values() { return this.#all.values() }
  entries() { return this.#all.entries() }
  [Symbol.iterator]() { return this.#all.entries() }
}

// --- streams & messaging (used by Next.js RSC hydration & React scheduler) ----------------

class ReadableStream {
  #source; #state = 'readable'; #queue = []; #reads = []; #reader = null; #error = undefined
  #closed; #resolveClosed; #rejectClosed; #hwm; #pulling = false; #controller
  constructor(source = {}, strategy = {}) {
    this.#source = source || {}
    this.#hwm = strategy && typeof strategy.highWaterMark === 'number' ? strategy.highWaterMark : 1
    this.#closed = new Promise((ok, no) => { this.#resolveClosed = ok; this.#rejectClosed = no })
    this.#closed.catch(() => {})
    const self = this
    this.#controller = {
      get desiredSize() { return self.#state === 'errored' ? null : self.#state === 'closed' ? 0 : Math.max(0, self.#hwm - self.#queue.length) },
      enqueue(chunk) {
        if (self.#state !== 'readable') return
        if (self.#reads.length) {
          const req = self.#reads.shift()
          req.resolve({value: chunk, done: false})
        } else {
          self.#queue.push(chunk)
        }
      },
      close() {
        if (self.#state !== 'readable') return
        self.#state = 'closed'
        while (self.#reads.length) self.#reads.shift().resolve({value: undefined, done: true})
        self.#resolveClosed()
      },
      error(e) {
        if (self.#state !== 'readable') return
        self.#state = 'errored'
        self.#error = e
        self.#queue.length = 0
        while (self.#reads.length) self.#reads.shift().reject(e)
        self.#rejectClosed(e)
      },
    }
    if (typeof this.#source.start === 'function') {
      try {
        const r = this.#source.start(this.#controller)
        if (r && typeof r.then === 'function') r.catch(e => this.#controller.error(e))
      } catch (e) { this.#controller.error(e) }
    }
  }
  get locked() { return this.#reader !== null }
  #pull() {
    if (this.#pulling || this.#state !== 'readable' || typeof this.#source.pull !== 'function') return
    this.#pulling = true
    Promise.resolve().then(() => {
      if (this.#state !== 'readable') { this.#pulling = false; return }
      try {
        const r = this.#source.pull(this.#controller)
        Promise.resolve(r).then(() => { this.#pulling = false }, e => { this.#pulling = false; this.#controller.error(e) })
      } catch (e) { this.#pulling = false; this.#controller.error(e) }
    })
  }
  getReader() {
    if (this.#reader) throw new TypeError('ReadableStream is locked')
    const self = this
    const reader = {
      get closed() { return self.#closed },
      read(view) {
        if (self.#reader !== reader) return Promise.reject(new TypeError('Reader lock was released'))
        if (self.#queue.length) {
          const value = self.#queue.shift()
          if (self.#queue.length < self.#hwm) self.#pull()
          return Promise.resolve({value, done: false})
        }
        if (self.#state === 'closed') return Promise.resolve({value: undefined, done: true})
        if (self.#state === 'errored') return Promise.reject(self.#error)
        return new Promise((resolve, reject) => {
          self.#reads.push({resolve, reject})
          self.#pull()
        })
      },
      cancel(reason) { return self.cancel(reason) },
      releaseLock() { if (self.#reader === reader) self.#reader = null },
    }
    this.#reader = reader
    return reader
  }
  cancel(reason) {
    if (this.#state === 'closed') return Promise.resolve()
    if (this.#state === 'errored') return Promise.reject(this.#error)
    this.#queue.length = 0
    this.#controller.close()
    if (typeof this.#source.cancel === 'function') {
      try { return Promise.resolve(this.#source.cancel(reason)) } catch (e) { return Promise.reject(e) }
    }
    return Promise.resolve()
  }
  pipeTo(dest) {
    const reader = this.getReader(), writer = dest.getWriter()
    const pump = () => reader.read().then(({value, done}) => {
      if (done) { reader.releaseLock(); return writer.close().finally(() => writer.releaseLock()) }
      return writer.write(value).then(pump)
    }, e => { reader.releaseLock(); return writer.abort(e).finally(() => writer.releaseLock()).then(() => { throw e }) })
    return pump()
  }
  pipeThrough(transform) {
    this.pipeTo(transform.writable).catch(() => {})
    return transform.readable
  }
  tee() {
    const reader = this.getReader()
    let c1, c2, reading = false
    const pull = () => {
      if (reading) return
      reading = true
      reader.read().then(({value, done}) => {
        reading = false
        if (done) { c1.close(); c2.close(); reader.releaseLock() }
        else { c1.enqueue(value); c2.enqueue(value) }
      }, e => { reading = false; c1.error(e); c2.error(e); reader.releaseLock() })
    }
    return [new ReadableStream({start(c) { c1 = c }, pull}), new ReadableStream({start(c) { c2 = c }, pull})]
  }
  [Symbol.asyncIterator]() {
    const reader = this.getReader()
    return {
      next: () => reader.read(),
      return: () => { reader.releaseLock(); return Promise.resolve({value: undefined, done: true}) },
      [Symbol.asyncIterator]() { return this },
    }
  }
}

class WritableStream {
  #sink; #locked = false; #state = 'writable'; #error = undefined
  #closed; #resolveClosed; #rejectClosed
  constructor(sink = {}) {
    this.#sink = sink || {}
    this.#closed = new Promise((ok, no) => { this.#resolveClosed = ok; this.#rejectClosed = no })
    this.#closed.catch(() => {})
    if (typeof this.#sink.start === 'function') {
      try { this.#sink.start({error: e => { this.#state = 'errored'; this.#error = e; this.#rejectClosed(e) }}) } catch (e) { this.#state = 'errored'; this.#error = e }
    }
  }
  get locked() { return this.#locked }
  getWriter() {
    if (this.#locked) throw new TypeError('WritableStream is locked')
    this.#locked = true
    const self = this
    return {
      get closed() { return self.#closed },
      get ready() { return self.#state === 'errored' ? Promise.reject(self.#error) : Promise.resolve() },
      get desiredSize() { return self.#state === 'writable' ? 1 : 0 },
      write(chunk) {
        if (self.#state === 'errored') return Promise.reject(self.#error)
        if (typeof self.#sink.write === 'function') {
          try { return Promise.resolve(self.#sink.write(chunk, {error: e => { self.#state = 'errored'; self.#error = e }})) }
          catch (e) { self.#state = 'errored'; self.#error = e; return Promise.reject(e) }
        }
        return Promise.resolve()
      },
      close() {
        self.#state = 'closed'
        const p = typeof self.#sink.close === 'function' ? Promise.resolve().then(() => self.#sink.close()) : Promise.resolve()
        return p.then(() => self.#resolveClosed(), e => { self.#rejectClosed(e); throw e })
      },
      abort(reason) {
        self.#state = 'errored'; self.#error = reason
        const p = typeof self.#sink.abort === 'function' ? Promise.resolve().then(() => self.#sink.abort(reason)) : Promise.resolve()
        return p.then(() => self.#rejectClosed(reason))
      },
      releaseLock() { self.#locked = false },
    }
  }
}

class TransformStream {
  constructor(transformer = {}) {
    let controller
    this.readable = new ReadableStream({start(c) { controller = c }})
    this.writable = new WritableStream({
      start() { if (typeof transformer.start === 'function') return transformer.start(controller) },
      write(chunk) {
        if (typeof transformer.transform === 'function') return transformer.transform(chunk, controller)
        controller.enqueue(chunk)
      },
      close() {
        const p = typeof transformer.flush === 'function' ? Promise.resolve(transformer.flush(controller)) : Promise.resolve()
        return p.then(() => controller.close())
      },
      abort(reason) { controller.error(reason) },
    })
  }
}

class MessagePort extends EventTarget {
  #other = null; #closed = false
  constructor() { super() }
  _link(other) { this.#other = other }
  postMessage(data) {
    if (this.#closed || !this.#other || this.#other.#closed) return
    const target = this.#other
    setTimeout(() => {
      if (target.#closed) return
      dispatch(target, new MessageEvent('message', {data}))
    }, 0)
  }
  start() {}
  close() { this.#closed = true }
}
handlers(MessagePort.prototype, ['message', 'messageerror'])

class MessageChannel {
  constructor() {
    this.port1 = new MessagePort()
    this.port2 = new MessagePort()
    this.port1._link(this.port2)
    this.port2._link(this.port1)
  }
}

class BroadcastChannel extends EventTarget {
  constructor(name) { super(); this.name = String(name) }
  postMessage() {}
  close() {}
}
handlers(BroadcastChannel.prototype, ['message', 'messageerror'])

function decodeBase64Bytes(s) {
  const bin = atob(s), out = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
  return out
}

class Response {
  #body; #bytes = null; #stream = null
  constructor(body = '', init = {}) {
    if (body instanceof ReadableStream) { this.#stream = body; this.#body = '' }
    else if (body instanceof ArrayBuffer) { this.#bytes = new Uint8Array(body); this.#body = '' }
    else if (ArrayBuffer.isView(body)) { this.#bytes = new Uint8Array(body.buffer, body.byteOffset, body.byteLength); this.#body = '' }
    else this.#body = body == null ? '' : String(body)
    this.status = init.status ?? 200
    this.statusText = init.statusText ?? (this.status === 200 ? 'OK' : '')
    this.ok = this.status >= 200 && this.status < 300
    this.url = init.url ?? ''
    this.headers = new Headers(init.headers)
    this.redirected = false
    this.type = 'basic'
    this.bodyUsed = false
  }
  get body() {
    if (this.#stream) return this.#stream
    const bytes = this.#bytes, text = this.#body
    return this.#stream = new ReadableStream({
      start(c) {
        if (bytes) { if (bytes.byteLength) c.enqueue(bytes) }
        else if (text.length) c.enqueue(new TextEncoder().encode(text))
        c.close()
      }
    })
  }
  text() {
    if (this.#stream && !this.#body && !this.#bytes) {
      const reader = this.#stream.getReader(), dec = new TextDecoder()
      let out = ''
      const read = () => reader.read().then(({value, done}) => {
        if (done) return out + dec.decode()
        out += typeof value === 'string' ? value : dec.decode(value, {stream: true})
        return read()
      })
      return read()
    }
    if (this.#bytes) return Promise.resolve(new TextDecoder().decode(this.#bytes))
    return Promise.resolve(this.#body)
  }
  json() { return this.text().then(JSON.parse) }
  clone() { return new Response(this.#bytes ? this.#bytes.slice() : this.#body, this) }
  arrayBuffer() {
    if (this.#stream && !this.#bytes && !this.#body) {
      const reader = this.#stream.getReader(), chunks = []
      let total = 0
      const read = () => reader.read().then(({value, done}) => {
        if (done) {
          const out = new Uint8Array(total)
          let off = 0
          for (const ch of chunks) { out.set(ch, off); off += ch.byteLength }
          return out.buffer
        }
        const chunk = typeof value === 'string' ? new TextEncoder().encode(value)
          : value instanceof ArrayBuffer ? new Uint8Array(value)
          : ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
          : new Uint8Array(0)
        if (chunk.byteLength) { chunks.push(chunk); total += chunk.byteLength }
        return read()
      })
      return read()
    }
    if (this.#bytes) return Promise.resolve(this.#bytes.slice().buffer)
    return Promise.resolve(new TextEncoder().encode(this.#body).buffer)
  }
  blob() { return this.arrayBuffer().then(buf => new Blob([buf], {type: this.headers.get('content-type') || ''})) }
}

// What `fetch` is asked for: the address, as a whole address, and how
class Request {
  constructor(input, init = {}) {
    const from = input instanceof Request ? input : null
    this.url = from ? from.url : native.resolve(String(input))
    this.method = String(init.method ?? from?.method ?? 'GET').toUpperCase()
    this.headers = new Headers(init.headers ?? from?.headers ?? {})
    for (const [k, d] of [['credentials', 'same-origin'], ['mode', 'cors'], ['cache', 'default'], ['redirect', 'follow'], ['referrer', 'about:client'],
                          ['referrerPolicy', ''], ['integrity', ''], ['keepalive', false], ['priority', 'auto']]) this[k] = init[k] ?? from?.[k] ?? d
    this.signal = init.signal ?? from?.signal ?? new AbortController().signal
    this.destination = ''
    this.bodyUsed = false
  }
  clone() { return new Request(this) }
}

// The page's `load` gives a file's text (and with Fetch.loader, supports request headers + response metadata).
function fetch(input, init = {}) {
  return new Promise((resolve, reject) => {
    const address = typeof input === 'string' ? input : input && input.url !== undefined ? input.url : String(input)
    const method = String(init.method ?? (input && input.method) ?? 'GET').toUpperCase()
    const rawHeaders = init.headers ?? (input && input.headers) ?? null
    const hdrs = []
    if (rawHeaders) {
      for (const [k, v] of new Headers(rawHeaders).entries()) hdrs.push(`${k}: ${v}`)
    }
    const rawBody = init.body ?? (input && input._body) ?? null
    const body = rawBody == null ? null : typeof rawBody === 'string' ? rawBody : (rawBody instanceof URLSearchParams ? rawBody.toString() : String(rawBody))
    const resolved = native.resolve(address)
    askFetch(address, hdrs, res => {
      if (res == null) return reject(new TypeError('Load failed'))
      const payload = method === 'HEAD' ? '' : (res && res.b64 ? decodeBase64Bytes(res.b64) : (typeof res === 'string' ? res : (res.text ?? '')))
      const url = (res && res.url) || resolved
      const status = (res && res.status) || 200
      const headers = res && res.type ? {'content-type': res.type} : {}
      const resp = new Response(payload, {status, url, headers})
      resp.redirected = !!(url && url !== resolved)
      resolve(resp)
    }, method, body)
  })
}

class XMLHttpRequest extends EventTarget {
  #method = 'GET'; #address = ''; #async = true; #headers = []; #resType = ''
  constructor() { super(); this.readyState = 0; this.status = 0; this.statusText = ''; this.responseText = ''; this.responseType = ''; this.responseURL = ''; this.timeout = 0; this.withCredentials = false; this.upload = new EventTarget() }
  open(method, address, async = true) { this.#method = String(method).toUpperCase(); this.#address = String(address); this.#async = async !== false; this.#headers = []; this.#state(1) }
  setRequestHeader(name, value) { this.#headers.push(`${name}: ${value}`) }
  getResponseHeader(name) { return String(name).toLowerCase() === 'content-type' && this.#resType ? this.#resType : null }
  getAllResponseHeaders() { return this.#resType ? `content-type: ${this.#resType}\r\n` : '' }
  overrideMimeType() {}
  abort() { this.#state(0) }
  get response() {
    if (this.responseType === 'json') { try { return JSON.parse(this.responseText) } catch (_) { return null } }
    return this.responseText
  }
  #state(n) { this.readyState = n; dispatch(this, new Event('readystatechange')) }
  send(data = null) {
    const body = data == null ? null : typeof data === 'string' ? data : (data instanceof URLSearchParams ? data.toString() : String(data))
    const done = res => {
      if (res == null) {
        this.#state(4)
        dispatch(this, new Event('error'))
      } else {
        this.status = res.status || 200
        this.statusText = 'OK'
        this.responseURL = res.url || native.resolve(this.#address)
        this.#resType = res.type || ''
        this.responseText = res.text ?? ''
        this.#state(4)
        dispatch(this, new Event('load'))
      }
      dispatch(this, new Event('loadend'))
    }
    // A script that doesn't wait can't have a file that's still on its way
    if (!this.#async) { const got = native.fetch(this.#address, this.#headers, this.#method, body); return done(got === false ? null : got) }
    setTimeout(() => askFetch(this.#address, this.#headers, done, this.#method, body), 0)
  }
}
Object.assign(XMLHttpRequest, {UNSENT: 0, OPENED: 1, HEADERS_RECEIVED: 2, LOADING: 3, DONE: 4})
handlers(XMLHttpRequest.prototype, ['readystatechange', 'load', 'error', 'loadend', 'abort', 'timeout', 'progress', 'loadstart'])

class AbortSignal extends EventTarget {
  constructor() { super(); this.aborted = false; this.reason = undefined }
  throwIfAborted() { if (this.aborted) throw this.reason }
  static abort(reason) { const s = new AbortSignal(); s.aborted = true; s.reason = reason ?? wrong('AbortError', 'The operation was aborted.'); return s }
  static timeout(ms) { const s = new AbortSignal(); setTimeout(() => stop(s, wrong('TimeoutError', 'The operation timed out.')), ms); return s }
}
handlers(AbortSignal.prototype, ['abort'])
function stop(signal, reason) {
  if (signal.aborted) return
  signal.aborted = true
  signal.reason = reason ?? wrong('AbortError', 'The operation was aborted.')
  dispatch(signal, new Event('abort'))
}
class AbortController {
  constructor() { this.signal = new AbortSignal() }
  abort(reason) { stop(this.signal, reason) }
}

// --- what a page keeps, for as long as it's open ------------------------------------------

class Storage {
  #all = new Map()
  get length() { return this.#all.size }
  key(i) { return [...this.#all.keys()][i] ?? null }
  getItem(name) { return this.#all.get(String(name)) ?? null }
  setItem(name, value) { this.#all.set(String(name), String(value)) }
  removeItem(name) { this.#all.delete(String(name)) }
  clear() { this.#all.clear() }
}

// --- the console --------------------------------------------------------------------------

function shown(x, depth = 0) {
  if (typeof x === 'string') return depth ? JSON.stringify(x) : x
  if (x === null || typeof x !== 'object') return typeof x === 'function' ? `function ${x.name}()` : String(x)
  if (x instanceof Error) return x.stack ? `${x.name}: ${x.message}\n${x.stack}` : `${x.name}: ${x.message}`
  if (x instanceof Element) return `<${x.localName}${x.id ? ' id="' + x.id + '"' : ''}${x.className ? ' class="' + x.className + '"' : ''}>`
  if (x instanceof Node) return x.nodeName
  if (depth > 2) return Array.isArray(x) ? '[…]' : '{…}'
  try {
    if (Array.isArray(x)) return '[' + x.map(v => shown(v, depth + 1)).join(', ') + ']'
    return '{' + Object.keys(x).map(k => `${k}: ${shown(x[k], depth + 1)}`).join(', ') + '}'
  } catch (_) { return String(x) }
}
const say = level => (...args) => native.log(level, args.map(a => shown(a)).join(' '))
const starts = new Map()
const console = {
  log: say('log'), info: say('info'), debug: say('debug'), warn: say('warn'), error: say('error'), trace: say('log'), dir: say('log'), table: say('log'),
  group: say('log'), groupCollapsed: say('log'), groupEnd() {}, clear() {}, count() {}, countReset() {},
  assert(ok, ...args) { if (!ok) say('error')('Assertion failed:', ...args) },
  time(name = 'default') { starts.set(name, native.now()) },
  timeEnd(name = 'default') { if (starts.has(name)) { say('log')(`${name}: ${(native.now() - starts.get(name)).toFixed(3)}ms`); starts.delete(name) } },
  timeLog(name = 'default') { if (starts.has(name)) say('log')(`${name}: ${(native.now() - starts.get(name)).toFixed(3)}ms`) },
}

// --- small things that a browser has ------------------------------------------------------

const LETTERS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
function btoa(text) {
  text = String(text)
  let out = ''
  for (let i = 0; i < text.length; i += 3) {
    const a = text.charCodeAt(i), b = text.charCodeAt(i + 1), c = text.charCodeAt(i + 2)
    if (a > 255 || b > 255 || c > 255) throw wrong('InvalidCharacterError', 'The string contains invalid characters.')
    const n = (a << 16) | ((b || 0) << 8) | (c || 0)
    out += LETTERS[n >> 18] + LETTERS[(n >> 12) & 63] + (i + 1 < text.length ? LETTERS[(n >> 6) & 63] : '=') + (i + 2 < text.length ? LETTERS[n & 63] : '=')
  }
  return out
}
function atob(text) {
  text = String(text).replace(/[\t\n\f\r ]/g, '').replace(/=+$/, '')
  if (/[^A-Za-z0-9+\/]/.test(text) || text.length % 4 === 1) throw wrong('InvalidCharacterError', 'The string contains invalid characters.')
  let out = '', bits = 0, n = 0
  for (const c of text) {
    n = (n << 6) | LETTERS.indexOf(c)
    bits += 6
    if (bits >= 8) { bits -= 8; out += String.fromCharCode((n >> bits) & 255) }
  }
  return out
}

// --- sheets that a script makes ------------------------------------------------------------
//
// `new CSSStyleSheet()` holds rules. The sheets in `document.adoptedStyleSheets` are drawn: their rules are the text of a
// <style> at the end of the <head>, which this file keeps up to date. A shadow tree's sheets aren't drawn, as its tree isn't.

const RULES = Symbol('rules')

// The rules of a sheet's text, each with its braces: `a{color:red} @media x{b{c:d}}` is two
function rules_of(text) {
  const out = []
  const push = rule => { rule = rule.replace(/^(?:\s*\/\*[^]*?\*\/)+/, '').trim(); if (rule) out.push(rule) }
  let depth = 0, start = 0, quote = ''
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (quote) { if (c === '\\') i++; else if (c === quote) quote = ''; continue }
    if (c === '"' || c === "'") quote = c
    else if (c === '/' && text[i + 1] === '*') { const end = text.indexOf('*/', i + 2); i = end < 0 ? text.length : end + 1 }
    else if (c === '{') depth++
    else if (c === '}' && depth > 0 && --depth === 0) { push(text.slice(start, i + 1)); start = i + 1 }
    else if (c === ';' && depth === 0) { const rule = text.slice(start, i + 1); if (/^(?:\s*\/\*[^]*?\*\/)*\s*@/.test(rule)) push(rule); start = i + 1 }
  }
  return out
}

class CSSStyleSheet {
  constructor(options = {}) {
    this[RULES] = []
    this._lastText = null
    this.disabled = !!options.disabled
    this.href = null
    this.ownerNode = null
    this.ownerRule = null
    this.parentStyleSheet = null
    this.title = null
    this.type = 'text/css'
    const media = [].concat(options.media ?? []).join(', ')
    this.media = {mediaText: media, length: media ? 1 : 0, item: i => i === 0 && media ? media : null, toString: () => media}
  }
  _syncFromNode() {
    if (!this.ownerNode || this.ownerNode.tagName !== 'STYLE') return
    const cur = this.ownerNode.textContent
    if (cur !== this._lastText) {
      this._lastText = cur
      this[RULES] = cur ? rules_of(cur) : []
    }
  }
  _syncToNode() {
    if (this.ownerNode && this.ownerNode.tagName === 'STYLE') {
      const text = this[RULES].join('\n')
      this._lastText = text
      this.ownerNode.textContent = text
    }
    adopted(this)
  }
  get cssRules() {
    this._syncFromNode()
    return this[RULES].map(text => ({cssText: text, selectorText: text.startsWith('@') ? undefined : text.slice(0, text.indexOf('{')).trim(), parentStyleSheet: this}))
  }
  get rules() { return this.cssRules }
  insertRule(rule, index = 0) {
    this._syncFromNode()
    rule = String(rule).trim()
    const one = rules_of(rule)
    if (one.length !== 1) throw wrong('SyntaxError', `Failed to parse the rule '${rule}'.`)
    if (index < 0 || index > this[RULES].length) throw wrong('IndexSizeError', 'The index is out of range.')
    this[RULES].splice(index, 0, one[0])
    this._syncToNode()
    return index
  }
  deleteRule(index) {
    this._syncFromNode()
    if (index < 0 || index >= this[RULES].length) throw wrong('IndexSizeError', 'The index is out of range.')
    this[RULES].splice(index, 1)
    this._syncToNode()
  }
  addRule(selector = 'undefined', style = 'undefined', index = this[RULES].length) { this.insertRule(`${selector}{${style}}`, index); return -1 }
  removeRule(index = 0) { this.deleteRule(index) }
  replaceSync(text) { this[RULES] = rules_of(String(text)).filter(r => !/^@import\b/i.test(r)); this._syncToNode() }
  replace(text) { try { this.replaceSync(text); return Promise.resolve(this) } catch (e) { return Promise.reject(e) } }
}

let adoptions = []       // the document's adopted sheets
let adoptedStyle = null  // the <style> that draws them
const shadowAdoptedSyncers = new Set()

// A list that draws the sheets again when a script changes what's in it: `document.adoptedStyleSheets.push(sheet)`
function taking(list) {
  return new Proxy(list, {set(target, key, value) { target[key] = value; adopted(); return true }, deleteProperty(target, key) { delete target[key]; adopted(); return true }})
}

// Draw the adopted sheets as they are now, or only when `changed` is one of them
function adopted(changed) {
  if (changed) for (const fn of shadowAdoptedSyncers) fn(changed)
  if (changed && !adoptions.includes(changed)) return
  const text = adoptions.filter(s => s instanceof CSSStyleSheet && !s.disabled).map(s => {
    const all = s[RULES].join('\n')
    return s.media.mediaText ? `@media ${s.media.mediaText} {\n${all}\n}` : all
  }).join('\n')
  if (!adoptedStyle) {
    if (!text) return
    adoptedStyle = document.createElement('style')
    adoptedStyle.setAttribute('data-adopted', '')
  }
  const head = document.head ?? document.documentElement
  if (adoptedStyle.parentNode !== head || adoptedStyle.nextSibling) head.appendChild(adoptedStyle)
  adoptedStyle.textContent = text
}

// Text as the bytes of UTF-8, and back. A half of a pair of UTF-16 units alone is written as U+FFFD.
class TextEncoder {
  get encoding() { return 'utf-8' }
  encode(text = '') {
    text = String(text)
    const out = new Uint8Array(text.length * 3)
    return out.slice(0, this.encodeInto(text, out).written)
  }
  encodeInto(text, into) {
    text = String(text)
    let read = 0, written = 0
    for (let i = 0; i < text.length; i++) {
      let c = text.charCodeAt(i), units = 1
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < text.length) {
        const d = text.charCodeAt(i + 1)
        if (d >= 0xdc00 && d <= 0xdfff) { c = 0x10000 + ((c - 0xd800) << 10) + (d - 0xdc00); units = 2 }
      }
      if (c >= 0xd800 && c <= 0xdfff) c = 0xfffd
      const size = c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4
      if (written + size > into.length) break
      if (size === 1) into[written++] = c
      else if (size === 2) { into[written++] = 0xc0 | (c >> 6); into[written++] = 0x80 | (c & 63) }
      else if (size === 3) { into[written++] = 0xe0 | (c >> 12); into[written++] = 0x80 | ((c >> 6) & 63); into[written++] = 0x80 | (c & 63) }
      else { into[written++] = 0xf0 | (c >> 18); into[written++] = 0x80 | ((c >> 12) & 63); into[written++] = 0x80 | ((c >> 6) & 63); into[written++] = 0x80 | (c & 63) }
      read += units
      i += units - 1
    }
    return {read, written}
  }
}

// What Windows-1252 has at 0x80 to 0x9f, where Latin-1 has codes that don't show
const WINDOWS_1252 = [0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
                      0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178]
const ENCODINGS = {'utf-8': 'utf-8', 'utf8': 'utf-8', 'unicode-1-1-utf-8': 'utf-8', 'utf-16le': 'utf-16le', 'utf-16': 'utf-16le', 'utf-16be': 'utf-16be',
                   'windows-1252': 'windows-1252', 'latin1': 'windows-1252', 'iso-8859-1': 'windows-1252', 'ascii': 'windows-1252', 'us-ascii': 'windows-1252',
                   'cp1252': 'windows-1252', 'x-user-defined': 'windows-1252'}

// Bytes as text: UTF-8, UTF-16 or Windows-1252. With `stream`, the bytes of a letter that's cut in two wait for the next call.
class TextDecoder {
  #left = []; #started = false
  constructor(label = 'utf-8', options = {}) {
    const encoding = ENCODINGS[String(label).trim().toLowerCase()]
    if (!encoding) throw new RangeError(`The encoding label provided ('${label}') is invalid.`)
    this.encoding = encoding
    this.fatal = !!options.fatal
    this.ignoreBOM = !!options.ignoreBOM
  }
  decode(input, options = {}) {
    let bytes = input === undefined ? new Uint8Array(0) : ArrayBuffer.isView(input) ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength) : new Uint8Array(input)
    if (this.#left.length) { const joined = new Uint8Array(this.#left.length + bytes.length); joined.set(this.#left); joined.set(bytes, this.#left.length); bytes = joined }
    this.#left = []
    const stream = !!options.stream
    let out = '', i = 0
    const bad = () => { if (this.fatal) throw new TypeError('The encoded data was not valid.'); out += '�' }
    if (this.encoding === 'windows-1252') {
      for (; i < bytes.length; i++) out += String.fromCharCode(bytes[i] >= 0x80 && bytes[i] < 0xa0 ? WINDOWS_1252[bytes[i] - 0x80] : bytes[i])
    } else if (this.encoding !== 'utf-8') {
      const little = this.encoding === 'utf-16le'
      const end = bytes.length - (bytes.length % 2)
      const units = []
      for (; i < end; i += 2) units.push(little ? bytes[i] | (bytes[i + 1] << 8) : (bytes[i] << 8) | bytes[i + 1])
      if (stream && units.length && units[units.length - 1] >= 0xd800 && units[units.length - 1] <= 0xdbff) { units.pop(); i -= 2 }
      for (let k = 0; k < units.length; k += 4096) out += String.fromCharCode(...units.slice(k, k + 4096))
      if (i < bytes.length) stream ? (this.#left = [...bytes.slice(i)]) : bad()
      i = bytes.length
    } else {
      const codes = []
      while (i < bytes.length) {
        const b = bytes[i]
        if (b < 0x80) { codes.push(b); i++; continue }
        const size = b >= 0xc2 && b <= 0xdf ? 2 : b >= 0xe0 && b <= 0xef ? 3 : b >= 0xf0 && b <= 0xf4 ? 4 : 0
        if (!size) { flush(); bad(); i++; continue }
        if (i + size > bytes.length) {
          // A letter cut off at the end: it waits for the next call, or it's one that can't be read
          let ok = true
          for (let k = i + 1; k < bytes.length; k++) if ((bytes[k] & 0xc0) !== 0x80) ok = false
          if (ok && stream) { this.#left = [...bytes.slice(i)]; break }
          if (ok) { flush(); bad(); break }
        }
        let c = b & (size === 2 ? 0x1f : size === 3 ? 0x0f : 0x07), k = 1
        for (; k < size; k++) {
          const next = bytes[i + k]
          if (next === undefined || (next & 0xc0) !== 0x80) break
          c = (c << 6) | (next & 63)
        }
        if (k < size || (size === 3 && (c < 0x800 || (c >= 0xd800 && c <= 0xdfff))) || (size === 4 && (c < 0x10000 || c > 0x10ffff))) { flush(); bad(); i += Math.max(1, k); continue }
        if (c >= 0x10000) { c -= 0x10000; codes.push(0xd800 + (c >> 10), 0xdc00 + (c & 1023)) } else codes.push(c)
        i += size
        if (codes.length >= 4096) flush()
      }
      flush()
      function flush() { if (codes.length) { out += String.fromCharCode(...codes); codes.length = 0 } }
    }
    if (!this.#started && !this.ignoreBOM && out.charCodeAt(0) === 0xfeff) out = out.slice(1)
    this.#started = stream
    return out
  }
}

const CSS_PROPS = new Set([
  'display', 'position', 'top', 'right', 'bottom', 'left', 'inset', 'z-index', 'float', 'clear', 'overflow', 'overflow-x', 'overflow-y',
  'box-sizing', 'width', 'height', 'min-width', 'max-width', 'min-height', 'max-height', 'aspect-ratio',
  'margin', 'margin-top', 'margin-right', 'margin-bottom', 'margin-left', 'padding', 'padding-top', 'padding-right', 'padding-bottom', 'padding-left',
  'border', 'border-width', 'border-style', 'border-color', 'border-radius', 'border-top-left-radius', 'border-top-right-radius',
  'border-bottom-right-radius', 'border-bottom-left-radius', 'border-collapse', 'outline', 'box-shadow', 'text-shadow',
  'background', 'background-color', 'background-image', 'background-size', 'background-position', 'background-repeat', 'background-clip',
  'color', 'opacity', 'visibility', 'mix-blend-mode', 'isolation', 'filter', 'backdrop-filter', '-webkit-backdrop-filter', 'clip-path', 'mask',
  'font', 'font-family', 'font-size', 'font-weight', 'font-style', 'line-height', 'letter-spacing', 'word-spacing',
  'text-align', 'text-decoration', 'text-transform', 'text-overflow', 'white-space', 'word-break', 'overflow-wrap', 'direction',
  'flex', 'flex-direction', 'flex-wrap', 'flex-flow', 'flex-grow', 'flex-shrink', 'flex-basis', 'justify-content', 'align-items', 'align-self', 'align-content', 'order', 'gap', 'row-gap', 'column-gap',
  'grid', 'grid-template', 'grid-template-columns', 'grid-template-rows', 'grid-column', 'grid-row', 'grid-area', 'grid-auto-flow', 'place-items', 'place-content',
  'transform', 'transform-origin', 'translate', 'rotate', 'scale', 'transition', 'transition-property', 'transition-duration', 'transition-timing-function', 'transition-delay',
  'animation', 'animation-name', 'animation-duration', 'animation-timing-function', 'animation-delay', 'animation-iteration-count', 'animation-fill-mode',
  'object-fit', 'object-position', 'cursor', 'pointer-events', 'user-select', 'will-change', 'appearance', 'container-type', 'container-name', 'content', 'accent-color',
])
const CSS = {
  escape(text) { return String(text).replace(/[^a-zA-Z0-9_ -￿-]/g, c => '\\' + c).replace(/^(-?)(\d)/, (_, dash, d) => dash + '\\3' + d + ' ') },
  supports(prop, value) {
    if (arguments.length === 1) {
      const text = String(prop).trim().replace(/^\((.*)\)$/, '$1').trim()
      const colon = text.indexOf(':')
      if (colon < 1) return false
      return CSS.supports(text.slice(0, colon), text.slice(colon + 1))
    }
    const p = String(prop).trim().toLowerCase(), v = String(value ?? '').trim()
    if (!p || !v) return false
    if (p.startsWith('--')) return true
    if (!CSS_PROPS.has(p)) return false
    if (p === 'display') return /^(block|inline|inline-block|flex|inline-flex|grid|inline-grid|none|contents|flow-root|table|table-row|table-cell|list-item)$/i.test(v)
    if (p === 'position') return /^(static|relative|absolute|fixed|sticky|-webkit-sticky)$/i.test(v)
    return true
  },
}

const crypto = {
  getRandomValues(array) {
    const bytes = native.random(array.byteLength), view = new Uint8Array(array.buffer, array.byteOffset, array.byteLength)
    view.set(bytes)
    return array
  },
  randomUUID() {
    const b = native.random(16)
    b[6] = (b[6] & 15) | 64
    b[8] = (b[8] & 63) | 128
    const hex = b.map(x => x.toString(16).padStart(2, '0')).join('')
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`
  },
}

function matchMedia(query) {
  const list = new EventTarget()
  return Object.assign(list, {media: String(query), matches: native.media(String(query)), onchange: null, addListener() {}, removeListener() {}})
}

let clipboardText = ''
const navigator = {
  userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) ' + native.app, appName: 'Netscape', appVersion: '5.0',
  vendor: 'Apple Computer, Inc.', platform: 'MacIntel', product: 'Gecko', language: 'en', languages: ['en'], onLine: true, cookieEnabled: false,
  hardwareConcurrency: 4, maxTouchPoints: 0, doNotTrack: null, javaEnabled: () => false, sendBeacon: () => false,
  clipboard: {
    writeText(text) { clipboardText = String(text ?? ''); return Promise.resolve() },
    readText() { return Promise.resolve(clipboardText) },
  },
}
const visualViewport = Object.defineProperties(new EventTarget(), Object.getOwnPropertyDescriptors({
  get offsetLeft() { return 0 }, get offsetTop() { return 0 },
  get pageLeft() { return 0 }, get pageTop() { return native.scroll() },
  get width() { return native.window()[0] }, get height() { return native.window()[1] },
  get scale() { return 1 },
  onresize: null, onscroll: null,
}))

const _navStart = Math.round(Date.now() - native.now())
const performance = {timeOrigin: _navStart, now: () => native.now(), mark() {}, measure() {}, clearMarks() {}, clearMeasures() {},
  getEntries: () => [], getEntriesByType: () => [], getEntriesByName: () => [],
  timing: {navigationStart: _navStart, fetchStart: _navStart, domainLookupStart: _navStart, domainLookupEnd: _navStart,
    connectStart: _navStart, connectEnd: _navStart, requestStart: _navStart, responseStart: _navStart, responseEnd: _navStart,
    domLoading: _navStart, domInteractive: _navStart, domContentLoadedEventStart: _navStart, domContentLoadedEventEnd: _navStart,
    domComplete: _navStart, loadEventStart: _navStart, loadEventEnd: _navStart}}

class PerformanceObserver {
  constructor(cb) { this._cb = cb }
  observe() {}
  disconnect() {}
  takeRecords() { return [] }
}
PerformanceObserver.supportedEntryTypes = []

class Blob {
  constructor(parts = [], options = {}) {
    this.type = String(options?.type ?? '').toLowerCase()
    const chunks = []
    for (const p of parts) {
      if (p instanceof Blob) chunks.push(p._bytes)
      else if (p instanceof ArrayBuffer) chunks.push(new Uint8Array(p))
      else if (ArrayBuffer.isView(p)) chunks.push(new Uint8Array(p.buffer, p.byteOffset, p.byteLength))
      else chunks.push(new TextEncoder().encode(String(p)))
    }
    let total = 0
    for (const c of chunks) total += c.byteLength
    this._bytes = new Uint8Array(total)
    let off = 0
    for (const c of chunks) { this._bytes.set(c, off); off += c.byteLength }
  }
  get size() { return this._bytes.byteLength }
  arrayBuffer() { return Promise.resolve(this._bytes.slice().buffer) }
  text() { return Promise.resolve(new TextDecoder().decode(this._bytes)) }
  slice(start = 0, end = this.size, type = '') {
    return new Blob([this._bytes.slice(start, end)], {type})
  }
}

class File extends Blob {
  constructor(parts, name, options = {}) {
    super(parts, options)
    this.name = String(name ?? '')
    this.lastModified = options?.lastModified ?? Date.now()
  }
}

class FileList extends Array {
  item(i) { return this[i] ?? null }
}

class FormData {
  constructor(form) {
    this._entries = []
    if (form instanceof Element) {
      for (const el of form.querySelectorAll('input, textarea, select')) {
        const name = el.getAttribute('name')
        if (!name || el.hasAttribute('disabled')) continue
        const t = (el.getAttribute('type') || '').toLowerCase()
        if ((t === 'checkbox' || t === 'radio') && !el.checked) continue
        this.append(name, el.value ?? '')
      }
    }
  }
  append(name, value, filename) {
    const v = value instanceof Blob ? (filename !== undefined ? new File([value], filename, {type: value.type}) : value) : String(value)
    this._entries.push([String(name), v])
  }
  set(name, value, filename) {
    const k = String(name)
    const v = value instanceof Blob ? (filename !== undefined ? new File([value], filename, {type: value.type}) : value) : String(value)
    let kept = false
    const next = []
    for (const e of this._entries) {
      if (e[0] === k) { if (!kept) { next.push([k, v]); kept = true } }
      else next.push(e)
    }
    if (!kept) next.push([k, v])
    this._entries = next
  }
  delete(name) { const k = String(name); this._entries = this._entries.filter(e => e[0] !== k) }
  get(name) { const k = String(name); const e = this._entries.find(x => x[0] === k); return e ? e[1] : null }
  getAll(name) { const k = String(name); return this._entries.filter(x => x[0] === k).map(x => x[1]) }
  has(name) { const k = String(name); return this._entries.some(x => x[0] === k) }
  entries() { return this._entries[Symbol.iterator]() }
  keys() { return this._entries.map(x => x[0])[Symbol.iterator]() }
  values() { return this._entries.map(x => x[1])[Symbol.iterator]() }
  forEach(cb, thisArg) { for (const [k, v] of this._entries) cb.call(thisArg, v, k, this) }
  [Symbol.iterator]() { return this.entries() }
}

class DOMParser {
  parseFromString(str, type = 'text/html') {
    const doc = Object.create(Document.prototype)
    doc[PARENT] = null; doc[FIRST] = null; doc[LAST] = null; doc[PREV] = null; doc[NEXT] = null; doc[CONNECTED] = false
    const html = document.createElement('html')
    const head = document.createElement('head')
    const body = document.createElement('body')
    html.appendChild(head); html.appendChild(body)
    link(doc, html, null)
    const s = String(str ?? '')
    if (s) body.innerHTML = s
    return doc
  }
}

function structuredClone(value, _seen = new WeakMap()) {
  if (value === null || typeof value !== 'object') return value
  if (_seen.has(value)) return _seen.get(value)
  if (value instanceof Date) return new Date(value.getTime())
  if (value instanceof RegExp) return new RegExp(value.source, value.flags)
  if (value instanceof ArrayBuffer) return value.slice(0)
  if (ArrayBuffer.isView(value)) {
    const buf = value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength)
    return value instanceof DataView ? new DataView(buf) : new value.constructor(buf)
  }
  if (value instanceof Map) {
    const out = new Map()
    _seen.set(value, out)
    for (const [k, v] of value) out.set(structuredClone(k, _seen), structuredClone(v, _seen))
    return out
  }
  if (value instanceof Set) {
    const out = new Set()
    _seen.set(value, out)
    for (const v of value) out.add(structuredClone(v, _seen))
    return out
  }
  if (value instanceof Error) {
    const out = new value.constructor(value.message)
    if (value.stack) out.stack = value.stack
    return out
  }
  if (Array.isArray(value)) {
    const out = new Array(value.length)
    _seen.set(value, out)
    for (let i = 0; i < value.length; i++) if (i in value) out[i] = structuredClone(value[i], _seen)
    return out
  }
  const out = {}
  _seen.set(value, out)
  for (const k of Object.keys(value)) out[k] = structuredClone(value[k], _seen)
  return out
}

function setHistoryUrl(url) {
  if (url === undefined || url === null || url === '') return
  try {
    const cur = new URL(location.href)
    const next = new URL(String(url), cur.href)
    if (next.origin === cur.origin || cur.origin === 'null') pushedHref = next.href
  } catch (_) {}
}
const history = {
  length: 1, state: null, scrollRestoration: 'auto',
  pushState(state, _unused, url) { this.state = state; this.length++; setHistoryUrl(url) },
  replaceState(state, _unused, url) { this.state = state; setHistoryUrl(url) },
  back() {}, forward() {}, go() {},
}

// --- elements that the page defines -------------------------------------------------------
//
// customElements.define gives a name its class. Each element of that name, in the page and made later, becomes an object of
// the class: its constructor runs, and its connectedCallback, disconnectedCallback and attributeChangedCallback are called
// as it goes into the page, comes out, and an attribute that it watches changes.

const promised = new Map()      // the names that a script waits for (whenDefined), with what ends each wait

// The elements of the defined names in `root`, with `root` itself when it's one and `self`, in the order of the page
function sorts(root, self = true) {
  if (!defined.size) return []
  const found = [...root.querySelectorAll([...defined.keys()].map(n => CSS.escape(n)).join(','))]
  return self && root.nodeType === 1 && defined.has(root.localName) ? [root, ...found] : found
}

// Make `e` an object of the class of its name: its constructor runs on it, and it's told of its attributes and that it's in the page
function upgrade(e) {
  const d = defined.get(e.localName)
  if (!d || e[MADE]) return
  e[MADE] = true
  Object.setPrototypeOf(e, d.C.prototype)
  upgrading = e
  try { new d.C() } catch (err) { report(err) } finally { upgrading = null }
  for (const name of d.watched) { const v = e.getAttribute(name); if (v != null) changed(e, name, null, v) }
  if (e.isConnected) connect(e)
}

function changed(e, name, old, value) {
  const d = defined.get(e.localName)
  if (d && d.watched.includes(name) && typeof e.attributeChangedCallback === 'function') {
    try { e.attributeChangedCallback(name, old, value, null) } catch (err) { report(err) }
  }
}

function connect(e) {
  if (e[INSIDE]) return
  e[INSIDE] = true
  if (typeof e.connectedCallback === 'function') try { e.connectedCallback() } catch (err) { report(err) }
}

function disconnect(e) {
  if (!e[INSIDE]) return
  e[INSIDE] = false
  if (typeof e.disconnectedCallback === 'function') try { e.disconnectedCallback() } catch (err) { report(err) }
}

// `root` went into the page: each defined element in it is made, or told that it's in the page again
function arrived(root, self = true) { for (const e of sorts(root, self)) e[MADE] ? connect(e) : upgrade(e) }
// `root` came out of the page
function left(root) { for (const e of sorts(root)) disconnect(e) }

const customElements = {
  define(name, C, options = {}) {
    name = String(name)
    if (!/^[a-z][^A-Z\s]*-[^A-Z\s]*$/.test(name)) throw wrong('SyntaxError', `"${name}" is not a valid custom element name`)
    if (defined.has(name)) throw wrong('NotSupportedError', `"${name}" has already been used with this registry`)
    if (typeof C !== 'function') throw new TypeError('The constructor of a custom element must be a function')
    if (NAMES.has(C)) throw wrong('NotSupportedError', 'This constructor has already been used with this registry')
    if (options && options.extends) {
      native.log('warn', `The page defined <${options.extends} is="${name}">, which this engine doesn't do, as Safari doesn't`)
      return
    }
    defined.set(name, {C, watched: [].concat(C.observedAttributes ?? []).map(n => String(n).toLowerCase())})
    NAMES.set(C, name)
    for (const e of document.querySelectorAll(CSS.escape(name))) upgrade(e)
    const wait = promised.get(name)
    if (wait) { promised.delete(name); wait.resolve(C) }
  },
  get(name) { const d = defined.get(String(name)); return d ? d.C : undefined },
  getName(C) { return NAMES.get(C) ?? null },
  whenDefined(name) {
    name = String(name)
    if (defined.has(name)) return Promise.resolve(defined.get(name).C)
    let wait = promised.get(name)
    if (!wait) {
      let resolve
      const promise = new Promise(r => { resolve = r })
      promised.set(name, wait = {promise, resolve})
    }
    return wait.promise
  },
  upgrade(root) { for (const e of sorts(root)) upgrade(e) },
}

// --- a click ------------------------------------------------------------------------------

// What a click on `target` does: the page's scripts hear it, then a tick box changes, or a video that shows its buttons
// starts or stops. True unless a script said to do no more.
function click(target, x, y) {
  const at = {bubbles: true, cancelable: true, clientX: x, clientY: y, screenX: x, screenY: y, detail: 1}
  if (!dispatch(target, new MouseEvent('click', at))) return false
  const film = target instanceof Element ? target.closest('video') : null
  if (film && film.controls) {
    film.paused ? film.play().catch(() => {}) : film.pause()
    return true
  }
  let field = target instanceof Element ? target.closest('input, label, button') : null
  if (field instanceof HTMLLabelElement) field = field.control
  if (field instanceof HTMLInputElement && !field.disabled && (field.type === 'checkbox' || field.type === 'radio')) {
    if (field.type === 'checkbox') nativeCheckedSet.call(field, !nativeCheckedGet.call(field))
    else {
      const name = field.name
      if (name) for (const other of document.querySelectorAll(`input[type="radio"][name="${CSS.escape(name)}"]`)) if (other !== field && other.form === field.form) nativeCheckedSet.call(other, false)
      nativeCheckedSet.call(field, true)
    }
    dispatch(field, new Event('input', {bubbles: true}))
    dispatch(field, new Event('change', {bubbles: true}))
  } else if (field && !field.disabled && field.form && (field instanceof HTMLButtonElement ? field.type === 'submit' : /^(submit|image)$/.test(field.type))) {
    submit(field.form, field)
  }
  return true
}

// Send a form, as the button `by` does, or the Return key with null. The page's scripts hear of it first, and one of them can say to do no more.
function submit(form, by) {
  const event = new Event('submit', {bubbles: true, cancelable: true})
  event.submitter = by
  if (dispatch(form, event)) { flush(); native.send(form[ID], by ? by[ID] : 0) }
}

// How far down a script asks the page to be scrolled: `scrollTo(0, 400)` or `scrollTo({top: 400})`
const down = (x, y) => Number(x !== null && typeof x === 'object' ? x.top : y) || 0
function scrollTo(x, y) { native.scrollTo(down(x, y)) }
function scrollBy(x, y) { native.scrollTo(native.scroll() + down(x, y)) }

// --- the window ---------------------------------------------------------------------------

class Window extends EventTarget {
  static [Symbol.hasInstance](x) { return x === global || (this.prototype != null && Object.prototype.isPrototypeOf.call(this.prototype, x)) }
}

document = Object.create(Document.prototype)
document[PARENT] = null
document[FIRST] = null
document[LAST] = null
document[PREV] = null
document[NEXT] = null
document[CONNECTED] = true
rootEl = hydrate(initial[0], initial[1])
link(document, rootEl, null)

const sized = i => ({configurable: true, enumerable: true, get: () => native.window()[i], set() {}})
const still = {configurable: true, enumerable: true, get: () => 0, set() {}}
const scrolled = {configurable: true, enumerable: true, get: () => native.scroll(), set() {}}
Object.defineProperties(global, {
  constructor: {configurable: true, writable: true, enumerable: false, value: Window},
  [Symbol.toStringTag]: {configurable: true, value: 'Window'},
  innerWidth: sized(0), innerHeight: sized(1), outerWidth: sized(0), outerHeight: sized(1),
  scrollX: still, scrollY: scrolled, pageXOffset: still, pageYOffset: scrolled, screenX: still, screenY: still, screenLeft: still, screenTop: still,
  location: {configurable: true, enumerable: true, get: () => location, set(v) { location.href = v }},
})

class XMLSerializer {
  serializeToString(node) {
    if (!node) return ''
    if (node.nodeType === 1) return node.outerHTML
    if (node.nodeType === 9) return node.documentElement ? node.documentElement.outerHTML : ''
    if (node.nodeType === 11) { let s = ''; for (const c of node.childNodes) s += this.serializeToString(c); return s }
    return String(node.textContent ?? '')
  }
}

const parentProxy = native.hasParent() ? {
  postMessage(data, targetOrigin = '*') {
    flush()
    let json
    try { json = JSON.stringify(data === undefined ? null : data) } catch (_) { json = 'null' }
    native.postParent(json, String(targetOrigin ?? '*'))
  },
  focus() {}, blur() {},
} : global

Object.assign(global, {
  Window, window: global, self: global, top: parentProxy, parent: parentProxy, frames: global, document, navigator, visualViewport, history, console, performance, crypto, customElements, CSS,
  localStorage: new Storage(), sessionStorage: new Storage(), devicePixelRatio: 2, length: 0, closed: false, name: '', origin: location.origin, isSecureContext: true,
  screen: {get width() { return native.window()[0] }, get height() { return native.window()[1] }, get availWidth() { return native.window()[0] },
    get availHeight() { return native.window()[1] }, colorDepth: 24, pixelDepth: 24, orientation: {type: 'landscape-primary', angle: 0}},
  addEventListener: (...a) => EventTarget.prototype.addEventListener.apply(global, a),
  removeEventListener: (...a) => EventTarget.prototype.removeEventListener.apply(global, a),
  dispatchEvent: event => dispatch(global, event),
  setTimeout, setInterval, clearTimeout, clearInterval: clearTimeout, requestAnimationFrame, cancelAnimationFrame: clearTimeout,
  requestIdleCallback: f => setTimeout(() => f({didTimeout: false, timeRemaining: () => 50}), 1), cancelIdleCallback: clearTimeout,
  queueMicrotask: microtask, fetch, atob, btoa, matchMedia, structuredClone,
  getComputedStyle: element => computed(element),
  getSelection: () => selection,
  scrollTo, scroll: scrollTo, scrollBy, focus() {}, blur() {}, print() {}, stop() {}, close() {}, postMessage(data, targetOrigin = '*') {
    const parsed = data === undefined ? null : structuredClone(data)
    setTimeout(() => dispatch(global, new MessageEvent('message', {data: parsed, origin: location.origin, source: global})), 0)
  },
  open() { return null },
  alert(text) { native.log('info', 'alert: ' + String(text ?? '')) },
  confirm(text) { native.log('info', 'confirm: ' + String(text ?? '')); return false },
  prompt(text) { native.log('info', 'prompt: ' + String(text ?? '')); return null },
  reportError: report,
  Image: function Image(width, height) {
    const img = document.createElement('img')
    if (width !== undefined) img.width = width
    if (height !== undefined) img.height = height
    return img
  },
  Option: function Option(text = '', value) {
    const o = document.createElement('option')
    o.textContent = text
    if (value !== undefined) o.value = value
    return o
  },
  Event, CustomEvent, UIEvent, MouseEvent, PointerEvent, WheelEvent, KeyboardEvent, FocusEvent, InputEvent, ErrorEvent, MessageEvent,
  PopStateEvent, HashChangeEvent, PageTransitionEvent, StorageEvent, PromiseRejectionEvent, TransitionEvent, AnimationEvent, ClipboardEvent, DragEvent, SubmitEvent, ProgressEvent,
  EventTarget, DOMException,
  Node, CharacterData, Text, Comment, DocumentFragment, ShadowRoot, Element, HTMLElement, HTMLMediaElement, HTMLVideoElement, HTMLAudioElement, SVGElement, Document, HTMLDocument: Document, NodeList, HTMLCollection,
  DOMTokenList, DOMRect, DOMRectReadOnly, NodeFilter, TreeWalker, Range, MutationObserver, IntersectionObserver, ResizeObserver, PerformanceObserver, URL, URLSearchParams, Headers, Request, Response,
  ReadableStream, WritableStream, TransformStream, MessageChannel, MessagePort, BroadcastChannel, Animation, KeyframeEffect, CSSAnimation, CSSTransition, DocumentTimeline,
  XMLHttpRequest, AbortController, AbortSignal, Storage, TextEncoder, TextDecoder, CSSStyleSheet, Blob, File, FileList, FormData, DOMParser, XMLSerializer,
})
handlers(global)

// --- what Julia calls ---------------------------------------------------------------------

return {
  flush,
  deliverMessage(dataJson, origin, sourceId) {
    try {
      let data = null
      try { data = JSON.parse(String(dataJson ?? 'null')) } catch (_) { data = dataJson }
      const srcEl = sourceId ? wrap(sourceId) : null
      const source = srcEl ? srcEl.contentWindow : parentProxy
      dispatch(global, new MessageEvent('message', {data, origin: String(origin ?? ''), source}))
    } finally { flush() }
  },
  tick(now) { try { return tick(now) } finally { flush() } },
  waiting: () => waiting(native.now()),
  // A click at a point of the page, on the element with the number `id`, or on the element that has the mouse to itself
  click(id, x, y) { try { return click(holder() ?? wrap(id) ?? document.body ?? document, x, y) } finally { flush() } },
  // Any other event, on the element with the number `id`, or on the window when it's 0. The page hears of a scroll on its document.
  fire(id, type, init) {
    try {
      const isPointer = /^pointer/.test(type)
      const C = type === 'wheel' ? WheelEvent : isPointer ? PointerEvent : /^(mouse|dblclick|contextmenu)/.test(type) ? MouseEvent : /^key/.test(type) ? KeyboardEvent : Event
      let target = id ? wrap(id) : type === 'scroll' ? document : global
      if (holder() && MOUSING.test(type)) {
        if (CROSSING.test(type)) return true
        target = locked
      } else if (isPointer) {
        const pid = Number(init && init.pointerId != null ? init.pointerId : 1)
        const cap = captured.get(pid)
        if (cap) {
          if (cap.isConnected) target = cap
          else captured.delete(pid)
        }
      }
      const ok = dispatch(target, new C(type, init ?? (type === 'scroll' ? {bubbles: true} : {})))
      if (type === 'pointerup' || type === 'pointercancel') {
        const pid = Number(init && init.pointerId != null ? init.pointerId : 1)
        const cap = captured.get(pid)
        if (cap) cap.releasePointerCapture(pid)
      }
      return ok
    } finally { flush() }
  },
  // The mouse/pointer crossed from element `oldId` to `newId`: fires pointerout/mouseout, pointerleave/mouseleave, pointerover/mouseover, pointerenter/mouseenter
  crossing(oldId, newId, init) {
    try {
      if (holder()) return
      const oldEl = oldId ? wrap(oldId) : null
      const newEl = newId ? wrap(newId) : null
      if (oldEl === newEl) return
      const base = init || {}
      const outInit = Object.assign({}, base, {bubbles: true, cancelable: true, relatedTarget: newEl})
      const leaveInit = Object.assign({}, base, {bubbles: false, cancelable: false, relatedTarget: newEl})
      const overInit = Object.assign({}, base, {bubbles: true, cancelable: true, relatedTarget: oldEl})
      const enterInit = Object.assign({}, base, {bubbles: false, cancelable: false, relatedTarget: oldEl})
      if (oldEl) {
        dispatch(oldEl, new PointerEvent('pointerout', outInit))
        dispatch(oldEl, new MouseEvent('mouseout', outInit))
        for (let n = oldEl; n instanceof Element; n = n[PARENT]) {
          if (newEl && n.contains(newEl)) break
          dispatch(n, new PointerEvent('pointerleave', leaveInit))
          dispatch(n, new MouseEvent('mouseleave', leaveInit))
        }
      }
      if (newEl) {
        dispatch(newEl, new PointerEvent('pointerover', overInit))
        dispatch(newEl, new MouseEvent('mouseover', overInit))
        const entered = []
        for (let n = newEl; n instanceof Element; n = n[PARENT]) {
          if (oldEl && n.contains(oldEl)) break
          entered.push(n)
        }
        for (let i = entered.length - 1; i >= 0; i--) {
          dispatch(entered[i], new PointerEvent('pointerenter', enterInit))
          dispatch(entered[i], new MouseEvent('mouseenter', enterInit))
        }
      }
    } finally { flush() }
  },
  // The number of the element that has the mouse to itself, or 0
  locked: () => holder() ? locked[ID] : 0,
  // Julia takes the mouse back, as Esc does
  unlock() { try { unlock() } finally { flush() } },
  // The element with the number `id` gets the keyboard, or with 0 the element that has it loses it
  focus(id) {
    try {
      const e = id ? wrap(id) : null
      if (e && typeof e.focus === 'function') e.focus()
      else if (focused) focused.blur()
    } finally { flush() }
  },
  // The text `value` was typed into the field with the number `id`
  input(id, value) {
    try {
      const field = wrap(id)
      // Update via the native prototype setter so framework value trackers (e.g. React's inputValueTracking)
      // still observe the change when the `input` event fires.
      if (field instanceof HTMLInputElement) nativeInputValueSet.call(field, value)
      else if (field instanceof HTMLTextAreaElement) nativeTextAreaValueSet.call(field, value)
      else field.value = value
      dispatch(field, new InputEvent('input', {bubbles: true, inputType: 'insertText'}))
    } finally { flush() }
  },
  // The form with the number `id` is sent, by the button with the number `by`, or by the Return key with 0
  submit(id, by) { try { submit(wrap(id), by ? wrap(by) : null) } finally { flush() } },
  // Select `optionId` in `<select>` `listId`
  select(listId, optionId) {
    try {
      const list = wrap(listId), chosen = wrap(optionId)
      if (!list) return
      for (const o of list.options) o.selected = (o === chosen)
    } finally { flush() }
  },
  // The <script> with the number `id` starts to run, or with 0 none runs now
  script(id) { running = id ? wrap(id) : null },
  // The page is read and its scripts have run
  ready() {
    try {
      state = 'interactive'
      dispatch(document, new Event('readystatechange'))
      dispatch(document, new Event('DOMContentLoaded', {bubbles: true}))
      state = 'complete'
      dispatch(document, new Event('readystatechange'))
      dispatch(global, new Event('load'))
    } finally { flush() }
  },
  // A promise failed and no script took the failure
  rejected(promise, reason) { report(reason) },
  // The numbers of the nodes that a script can still reach
  alive() {
    const ids = []
    for (const [id, ref] of wrappers) ref.deref() ? ids.push(id) : wrappers.delete(id)
    return ids
  },
}
})
"""
