import { Controller } from "@hotwired/stimulus"

// Copies a fixed piece of text to the clipboard and says whether it worked.
export default class extends Controller {
  static targets = ["status"]
  static values = { text: String }

  async copy() {
    try {
      await navigator.clipboard.writeText(this.textValue)
      this.statusTarget.textContent = "Copied"
    } catch {
      this.statusTarget.textContent = "Couldn't copy. Select the caption below instead."
    }
  }
}
