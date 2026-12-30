// phx-hook="Attach" on the composer: takes files from the paperclip, a paste or
// a drop anywhere on the page, makes large pictures smaller and gives them to
// LiveView's upload. While files are dragged over the page, <html>, which
// LiveView never patches, has the class "dropping".

// Models scale pictures down to about this many pixels a side anyway.
const LARGEST = 2048

let preparing = 0
// Whether files were taken in that LiveView doesn't know of yet, so a message would leave without them.
export const attaching = () => preparing > 0

export const Attach = {
  mounted() {
    this.events = new AbortController()
    const {signal} = this.events
    const picker = this.el.querySelector("#attach-picker")
    this.el.addEventListener("click", event => {
      if (event.target.closest("#attach")) picker.click()
    }, {signal})
    picker.addEventListener("change", () => {
      this.add([...picker.files])
      picker.value = ""
    }, {signal})

    document.addEventListener("paste", event => {
      // Not into another field. Text copied from a document can come with a picture of itself,
      // while macOS Finder places only the copied filename(s) in text/plain alongside the file data.
      const field = event.target.closest?.("input, textarea, [contenteditable]")
      const files = [...event.clipboardData.files]
      const hasText = event.clipboardData.types.includes("text/plain")
      if (files.length === 0 || (field && field.id !== "chat-input") || (hasText && !isFilenameOnlyText(event.clipboardData, files))) return
      event.preventDefault()
      this.add(files)
    }, {signal})

    const dropping = on => document.documentElement.classList.toggle("dropping", on)
    const drag = run => event => {
      if (!event.dataTransfer?.types.includes("Files")) return
      event.preventDefault()
      run(event)
    }
    document.addEventListener("dragenter", drag(() => dropping(true)), {signal})
    document.addEventListener("dragover", drag(event => {
      event.dataTransfer.dropEffect = "copy"
      // Older Safaris name no related target below, so they take the hint away on every element passed.
      dropping(true)
    }), {signal})
    // Without a related target the pointer left the window.
    document.addEventListener("dragleave", drag(event => { if (!event.relatedTarget) dropping(false) }), {signal})
    document.addEventListener("drop", drag(event => {
      dropping(false)
      const items = [...event.dataTransfer.items].filter(item => item.kind === "file" && !item.webkitGetAsEntry?.()?.isDirectory)
      this.add(items.map(item => item.getAsFile()))
    }), {signal})
  },

  // The page starts afresh after a lost connection, and an upload is gone with it.
  disconnected() { this.lost = !!this.el.querySelector("[data-uploading]") },
  reconnected() {
    if (this.lost) {
      const note = document.getElementById("voice-note")
      if (note) note.textContent = "The connection dropped while a file was uploading. Attach it again."
    }
    this.lost = false
  },

  destroyed() {
    this.events.abort()
    document.documentElement.classList.remove("dropping")
  },

  async add(files) {
    preparing++
    try {
      const ready = await Promise.all(files.map(smaller))
      if (ready.length > 0) this.upload("files", ready)
    } finally {
      preparing--
    }
  },
}

// Finder on macOS copies the filename(s) as text/plain alongside the file items.
function isFilenameOnlyText(clipboardData, files) {
  if (typeof clipboardData.getData !== "function") return false
  if (clipboardData.types.includes("text/html") || clipboardData.types.includes("text/rtf")) return false
  const text = clipboardData.getData("text/plain")?.trim()
  if (!text) return false
  // Chrome hands over a file's name decomposed, the text as Finder wrote it.
  const lines = text.split(/\r?\n/).map(line => line.trim().normalize()).filter(Boolean)
  const names = files.map(f => f.name.normalize())
  return lines.length === names.length && lines.every((line, i) => line === names[i])
}

// A large picture as a JPEG that a model still reads well. Anything else, and
// a picture this browser can't open, stays as it is.
export async function smaller(file) {
  if (!/^image\/(png|jpeg|webp|heic|heif)$/.test(file.type)) return file
  try {
    const picture = await createImageBitmap(file)
    const scale = Math.min(1, LARGEST / Math.max(picture.width, picture.height))
    const readable = !/hei[cf]$/.test(file.type)
    if (readable && scale === 1 && file.size < 2_000_000) return file
    const canvas = document.createElement("canvas")
    canvas.width = Math.round(picture.width * scale)
    canvas.height = Math.round(picture.height * scale)
    const ctx = canvas.getContext("2d")
    // JPEG has no transparency, and black would hide dark text.
    ctx.fillStyle = "#fff"
    ctx.fillRect(0, 0, canvas.width, canvas.height)
    ctx.drawImage(picture, 0, 0, canvas.width, canvas.height)
    const blob = await new Promise(done => canvas.toBlob(done, "image/jpeg", 0.9))
    if (!blob || (readable && blob.size >= file.size)) return file
    return new File([blob], file.name.replace(/\.\w+$/, "") + ".jpg", {type: "image/jpeg"})
  } catch {
    return file
  }
}
