// LiveView leaves a focused field's value alone, so a line the assistant saves
// while the Notes or Memory field has focus would only show after a click
// elsewhere. When the user hasn't typed since the last update, the hook shows
// the new text anyway and sends focus_* again, so a later edit is merged with
// what is now on screen (AppLive.save_file/5).
export const LiveFile = {
  mounted() { this.shown = this.el.value },
  beforeUpdate(toEl) { this.incoming = toEl.value },
  updated() {
    const el = this.el
    if (el.value === this.incoming) {
      this.shown = el.value
    } else if (document.activeElement === el && el.value === this.shown) {
      el.value = this.shown = this.incoming
      this.pushEvent(el.getAttribute("phx-focus"), {value: el.value}, () => {})
    }
  },
}
