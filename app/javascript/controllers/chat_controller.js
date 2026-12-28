import { Controller } from "@hotwired/stimulus"
import { Turbo } from "@hotwired/turbo-rails"

// Keeps the message log in step with the server and scrolled to the newest message.
//
// Turbo Streams are never replayed: a broadcast sent while the socket was down (laptop
// asleep, phone in the background, a deploy) or before the page subscribed is simply lost,
// and a page restored from Turbo's cache shows the log as it was when it was cached. So
// every time the chat's stream subscribes, the log is fetched again from syncUrl.
//
// Scrolling sticks to the bottom only while the reader is already there, so a resync or
// a reply doesn't pull them away from history they've scrolled up to read. Sending a
// message pins it again.
export default class extends Controller {
  static targets = ["log", "stream"]
  static values = { syncUrl: String }

  connect() {
    this.pinned = true
    this.scrollToBottom()

    this.logObserver = new MutationObserver(() => this.stick())
    this.logObserver.observe(this.logTarget, { childList: true, subtree: true })

    this.onScroll = () => { this.pinned = this.nearBottom() }
    this.logTarget.addEventListener("scroll", this.onScroll, { passive: true })

    // Images in messages finish loading after the scroll and push the log down.
    this.onLoad = () => this.stick()
    this.logTarget.addEventListener("load", this.onLoad, true)

    // A broadcast rendered while a resync is in flight may be missing from its response,
    // which replaces the whole log, so it calls for another resync.
    this.onStreamRender = () => { if (this.syncing) this.stale = true }
    document.addEventListener("turbo:before-stream-render", this.onStreamRender)
  }

  disconnect() {
    this.logObserver?.disconnect()
    this.logTarget.removeEventListener("scroll", this.onScroll)
    this.logTarget.removeEventListener("load", this.onLoad, true)
    document.removeEventListener("turbo:before-stream-render", this.onStreamRender)
    this.abortController?.abort()
  }

  // turbo-cable-stream-source sets `connected` when its subscription is confirmed, and
  // again after every reconnect.
  streamTargetConnected(element) {
    this.streamObserver = new MutationObserver(() => {
      if (element.hasAttribute("connected")) this.sync()
    })
    this.streamObserver.observe(element, { attributes: true, attributeFilter: ["connected"] })
  }

  streamTargetDisconnected() {
    this.streamObserver?.disconnect()
  }

  pin() {
    this.pinned = true
    this.scrollToBottom()
  }

  async sync() {
    this.abortController?.abort()
    const abortController = this.abortController = new AbortController()

    const url = new URL(this.syncUrlValue, window.location.href)
    if (this.logTarget.querySelector("#thinking")) url.searchParams.set("thinking", "1")

    this.syncing = true
    this.stale = false
    try {
      const response = await fetch(url, {
        headers: { Accept: "text/vnd.turbo-stream.html" },
        credentials: "same-origin",
        signal: abortController.signal
      })
      if (!response.ok) return

      const html = await response.text()
      this.syncing = false
      Turbo.renderStreamMessage(html)
      if (this.stale) this.sync()
    } catch (error) {
      if (error.name !== "AbortError") console.warn("Chat log resync failed", error)
    } finally {
      if (this.abortController === abortController) this.syncing = false
    }
  }

  stick() {
    if (this.pinned) this.scrollToBottom()
  }

  nearBottom() {
    const log = this.logTarget
    return log.scrollHeight - log.scrollTop - log.clientHeight < 80
  }

  scrollToBottom() {
    this.logTarget.scrollTop = this.logTarget.scrollHeight
  }
}
