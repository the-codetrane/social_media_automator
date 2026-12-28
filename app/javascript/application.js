// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import "@hotwired/turbo-rails"
import "controllers"
import "Chart.bundle"
import "chartkick"
import { Turbo } from "@hotwired/turbo-rails"
import { useStyledConfirm } from "component_library_2100"
// Every data-turbo-confirm opens the layout's styled dialog instead of the browser's confirm().
useStyledConfirm(Turbo)

// Registers the push service worker. Scoped to the whole app so a notification
// tapped from the Home Screen install opens any page.
if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("/service-worker", { scope: "/" })
}
