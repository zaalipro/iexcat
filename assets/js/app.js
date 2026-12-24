// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/iexcat"
import topbar from "../vendor/topbar"
import {Orb, mountStaticOrbs} from "./orb"
import {Voice} from "./voice_hook"
import {AudioDevices} from "./audio_devices"
import {VoiceShortcuts} from "./shortcuts"
import {LiveFile} from "./live_file"
import {KeyOrder} from "./key_order"
import {SidebarMenu} from "./sidebar_menu"
import {VoicePreview} from "./voice_preview"
import {Strands} from "./strands"
import {Activity} from "./activity"
import {Attach} from "./attach"
import {bindSizes} from "./sizes"

// Unsubmitted keys belong to their own field, not the LiveView render tree.
const ApiKey = {
  mounted() {
    this.handleEvent("clear-api-key", ({id}) => {
      if (this.el.id === id) this.el.value = ""
    })
  },
  updated() { this.el.placeholder = this.el.dataset.placeholder },
}

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  // The offset turns the times in Activity into this browser's. After a lost
  // connection, `tab` and `unfolded` keep the side pane and the searches as they were.
  params: () => ({
    _csrf_token: csrfToken,
    utc_offset: -new Date().getTimezoneOffset(),
    time_zone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    tab: document.getElementById("side")?.dataset.tab,
    unfolded: document.getElementById("app")?.dataset.unfolded,
  }),
  hooks: {...colocatedHooks, Orb, Voice, AudioDevices, VoiceShortcuts, ApiKey, LiveFile, KeyOrder, SidebarMenu, VoicePreview, Strands, Activity, Attach},
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#EC4E14"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// Fields save when they lose the focus. Back would take the field away before that.
window.addEventListener("phx:navigate", ({detail}) => { if (detail.pop) document.activeElement?.blur() })

// connect if there are any LiveViews on the page
liveSocket.connect()

bindSizes()

// The sign-in page is not a LiveView, so its orb is started here.
mountStaticOrbs()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

