import {test} from "node:test"
import assert from "node:assert/strict"
import {Attach, attaching, smaller} from "../../assets/js/attach.js"

const file = (name, type, size = 10) => new File([new Uint8Array(size)], name, {type})

// A page with the composer, which collects what it uploads.
function composer(t) {
  const classes = new Set()
  const uploads = []
  const picker = Object.assign(new EventTarget(), {files: [], value: "x", clicks: 0, click() { this.clicks++ }})
  globalThis.document = Object.assign(new EventTarget(), {
    documentElement: {classList: {toggle: (name, on) => on ? classes.add(name) : classes.delete(name), remove: name => classes.delete(name)}},
  })
  const hook = Object.assign(Object.create(Attach), {
    el: Object.assign(new EventTarget(), {querySelector: () => picker}),
    upload: (name, files) => uploads.push([name, files.map(f => f.name)]),
  })
  hook.mounted()
  t.after(() => { hook.destroyed(); delete globalThis.document })
  const send = (type, props) => {
    const event = Object.assign(new Event(type, {cancelable: true}), props)
    document.dispatchEvent(event)
    return event
  }
  return {classes, uploads, picker, send, settled: () => new Promise(resolve => setTimeout(resolve))}
}

test("files dropped anywhere are uploaded, and folders are left out", async t => {
  const {classes, uploads, send, settled} = composer(t)
  const item = (f, isDirectory = false) => ({kind: "file", getAsFile: () => f, webkitGetAsEntry: () => ({isDirectory})})
  const dataTransfer = {types: ["Files"], items: [item(file("a.pdf", "application/pdf")), item(file("folder", ""), true), {kind: "string"}]}

  assert.equal(send("dragenter", {dataTransfer}).defaultPrevented, true)
  assert.equal(classes.has("dropping"), true)
  send("dragleave", {dataTransfer, relatedTarget: {}})
  assert.equal(classes.has("dropping"), true)
  // An older Safari names no related target when it only passes an element.
  send("dragleave", {dataTransfer, relatedTarget: null})
  send("dragover", {dataTransfer})
  assert.equal(classes.has("dropping"), true)
  // Out of the window and back.
  send("dragleave", {dataTransfer, relatedTarget: null})
  assert.equal(classes.has("dropping"), false)

  send("dragenter", {dataTransfer})
  assert.equal(send("drop", {dataTransfer}).defaultPrevented, true)
  assert.equal(classes.has("dropping"), false)
  await settled()
  assert.deepEqual(uploads, [["files", ["a.pdf"]]])
})

test("text dragged over the page is left alone", t => {
  const {classes, send} = composer(t)
  assert.equal(send("dragenter", {dataTransfer: {types: ["text/plain"]}}).defaultPrevented, false)
  assert.equal(classes.size, 0)
})

test("a pasted screenshot is uploaded, but not text, nor into another field", async t => {
  const {uploads, send, settled} = composer(t)
  const paste = (types, field) => {
    const event = new Event("paste", {cancelable: true})
    Object.assign(event, {clipboardData: {types, files: [file("image.png", "image/png")]}})
    Object.defineProperty(event, "target", {value: {closest: () => field}})
    document.dispatchEvent(event)
    return event.defaultPrevented
  }
  assert.equal(paste(["text/plain", "Files"], {id: "chat-input"}), false)
  assert.equal(paste(["Files"], {id: "notes"}), false)
  assert.equal(paste(["Files"], {id: "chat-input"}), true)
  assert.equal(paste(["Files"], null), true)
  await settled()
  assert.deepEqual(uploads, [["files", ["image.png"]], ["files", ["image.png"]]])
})

test("Finder-copied files whose text/plain only matches filenames are uploaded, while document text+image is skipped", async t => {
  const {uploads, settled} = composer(t)
  const pasteWithText = (files, types, plainText) => {
    const event = new Event("paste", {cancelable: true})
    Object.assign(event, {
      clipboardData: {
        types,
        files,
        getData: type => (type === "text/plain" ? plainText : ""),
      },
    })
    Object.defineProperty(event, "target", {value: {closest: () => ({id: "chat-input"})}})
    document.dispatchEvent(event)
    return event.defaultPrevented
  }

  // Finder single image: text/plain is just the filename.
  assert.equal(
    pasteWithText([file("photo.png", "image/png")], ["text/plain", "Files"], "photo.png"),
    true
  )
  // Finder multiple files: text/plain is newline-separated filenames.
  assert.equal(
    pasteWithText(
      [file("a.png", "image/png"), file("b.pdf", "application/pdf")],
      ["text/plain", "Files"],
      "a.png\nb.pdf"
    ),
    true
  )
  // An accented name: the file's is decomposed, the text's is not.
  assert.equal(
    pasteWithText([file("Cafe\u0301.png", "image/png")], ["text/plain", "Files"], "Caf\u00e9.png"),
    true
  )
  // Document text + bitmap image: text/plain does not match filename, or text/html is present.
  assert.equal(
    pasteWithText([file("image.png", "image/png")], ["text/plain", "Files"], "Copied paragraph"),
    false
  )
  assert.equal(
    pasteWithText([file("photo.png", "image/png")], ["text/plain", "text/html", "Files"], "photo.png"),
    false
  )

  await settled()
  assert.deepEqual(uploads, [["files", ["photo.png"]], ["files", ["a.png", "b.pdf"]], ["files", ["Cafe\u0301.png"]]])
})

test("files count as being attached until LiveView has them", async t => {
  const {uploads, picker, settled} = composer(t)
  picker.files = [file("a.txt", "text/plain")]
  picker.dispatchEvent(new Event("change"))
  assert.equal(attaching(), true)
  assert.deepEqual(uploads, [])
  await settled()
  assert.equal(attaching(), false)
  assert.equal(uploads.length, 1)
})

test("an upload lost with the connection is said so, once", t => {
  composer(t)
  const note = {textContent: ""}
  document.getElementById = id => id === "voice-note" ? note : null
  let uploading = {}
  const hook = Object.assign(Object.create(Attach), {el: {querySelector: () => uploading}})
  hook.disconnected()
  uploading = null
  hook.reconnected()
  assert.match(note.textContent, /Attach it again/)

  note.textContent = ""
  hook.disconnected()
  hook.reconnected()
  assert.equal(note.textContent, "")
})

test("the same file can be picked twice", async t => {
  const {uploads, picker, settled} = composer(t)
  picker.files = [file("a.txt", "text/plain")]
  picker.dispatchEvent(new Event("change"))
  await settled()
  assert.equal(picker.value, "")
  assert.deepEqual(uploads, [["files", ["a.txt"]]])
})

test("only large pictures are made smaller", async t => {
  const drawn = []
  let encoded = 1000
  globalThis.document = {createElement: () => ({
    getContext: () => ({fillRect() {}, drawImage(_picture, _x, _y, width, height) { drawn.push([width, height]) }}),
    toBlob(done, type) { done(new Blob([new Uint8Array(encoded)], {type})) },
  })}
  globalThis.createImageBitmap = async f => {
    if (f.name.startsWith("broken")) throw new Error("not a picture")
    return f.name.startsWith("large") ? {width: 4096, height: 3000} : {width: 800, height: 600}
  }
  t.after(() => { delete globalThis.document; delete globalThis.createImageBitmap })

  for (const same of [file("a.txt", "text/plain"), file("a.gif", "image/gif"), file("small.png", "image/png"), file("broken.png", "image/png")])
    assert.equal(await smaller(same), same)

  const large = await smaller(file("large.shot.png", "image/png", 5000))
  assert.deepEqual([large.name, large.type, large.size], ["large.shot.jpg", "image/jpeg", 1000])
  // Safari opens an iPhone's photos, which no model does.
  assert.equal((await smaller(file("small.heic", "image/heic"))).name, "small.jpg")
  assert.deepEqual(drawn, [[2048, 1500], [800, 600]])

  // Not when that saves nothing.
  encoded = 9000
  const flat = file("large.png", "image/png", 5000)
  assert.equal(await smaller(flat), flat)
})
