import { Controller } from "@hotwired/stimulus"

// Asks for notification permission once, then registers the browser's push
// endpoint with the app. Hidden entirely when push is unsupported, already
// decided, or dismissed.
export default class extends Controller {
  static targets = ["prompt", "iosHint"]
  static values = { vapidPublicKey: String }

  connect() {
    if (!this.isPushSupported()) { this.element.hidden = true; return }

    // Already granted: re-register silently, since endpoints rotate.
    if (Notification.permission === "granted") {
      this.element.hidden = true
      this.register()
      return
    }

    if (Notification.permission !== "default") { this.element.hidden = true; return }
    if (localStorage.getItem("smaPushPromptDismissed")) { this.element.hidden = true; return }

    // iOS only allows push from a Home Screen install, so show the hint there
    // instead of a button that cannot work.
    if (this.isIOS() && !this.isStandalone()) {
      if (this.hasIosHintTarget) this.iosHintTarget.hidden = false
      return
    }

    this.promptTarget.hidden = false
  }

  async subscribe() {
    const permission = await Notification.requestPermission()
    if (permission !== "granted") { this.element.hidden = true; return }

    await this.register()
    this.element.hidden = true
  }

  async register() {
    try {
      const registration = await navigator.serviceWorker.ready
      const sub = await registration.pushManager.subscribe({
        userVisibleOnly: true,
        applicationServerKey: this.urlBase64ToUint8Array(this.vapidPublicKeyValue)
      })

      await fetch("/push_subscriptions", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]').content
        },
        body: JSON.stringify({
          push_subscription: {
            endpoint: sub.endpoint,
            p256dh_key: this.arrayBufferToBase64Url(sub.getKey("p256dh")),
            auth_key: this.arrayBufferToBase64Url(sub.getKey("auth")),
            user_agent: navigator.userAgent.slice(0, 500)
          }
        })
      })
    } catch (error) {
      console.error("[SMA] Push subscription failed:", error)
    }
  }

  dismiss() {
    localStorage.setItem("smaPushPromptDismissed", "1")
    this.element.hidden = true
  }

  isPushSupported() {
    return "serviceWorker" in navigator && "PushManager" in window && "Notification" in window
  }

  isIOS() {
    return /iphone|ipad|ipod/i.test(navigator.userAgent)
  }

  isStandalone() {
    return window.matchMedia("(display-mode: standalone)").matches || navigator.standalone === true
  }

  // Web Push requires URL-safe base64 (no +, / or = padding).
  arrayBufferToBase64Url(buffer) {
    const bytes = new Uint8Array(buffer)
    let binary = ""
    for (const byte of bytes) binary += String.fromCharCode(byte)
    return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
  }

  urlBase64ToUint8Array(base64String) {
    const padding = "=".repeat((4 - (base64String.length % 4)) % 4)
    const base64 = (base64String + padding).replace(/-/g, "+").replace(/_/g, "/")
    return Uint8Array.from(atob(base64), (c) => c.charCodeAt(0))
  }
}
