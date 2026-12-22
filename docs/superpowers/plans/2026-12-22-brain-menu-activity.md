# Brain providers, menu, answer length and Activity: build plan

**Spec:** `docs/superpowers/specs/2026-12-22-brain-menu-activity-design.md`

**Global constraints**
- The smallest version that does what the spec says. No handling for rare cases nobody asked for; mention them in the report instead.
- No new dependency, process or generic layer. One migration: `sessions.choices`.
- The stored provider and key must keep working without a data migration, and an older image must still run on the new database.
- Follow `AGENTS.md` (Phoenix 1.8, HEEx class lists, `<.icon>`, ids on key elements, `<.input>` where it fits). Comments only for what the code can't say.
- Colours, type and radii come from the `:root` tokens and the existing classes in `assets/css/app.css`. Sentence case. Works at 1024 px and up, on a 375 px phone, and by keyboard.
- Tests are offline and use the fakes in `test/support`. Finish with `env -u GROQ_API_KEY -u TAVILY_HIKARI_TOKEN mix precommit` and, when JS changed, `node --experimental-default-type=module --test test/js/*.test.mjs`.

## Task 1: Providers, choices, length (back end)

**`Iexcat.Settings`**
- A provider's id is also its settings key and its secret name. The first is `"brain"`; `add_brain/0` makes `"brain_" <> 8 hex digits`.
- Defaults: `"brains" => ["brain"]`, `"brain_id" => "brain"`, `"answers" => %{"length" => "short"}`; the `"brain"` default gains `"name" => ""`. `Settings.put([id, "model"], v)` works for any provider as it does for `"brain"`.
- `brain_ids(settings) :: [String.t()]`: `settings["brains"]`, never empty.
- `brain(settings, id \\ nil) :: map()`: provider `id`, or the default one (`"brain_id"`, else the first), merged over the `"brain"` defaults, with `"id"` and a `"label"`: its name, else its endpoint's host, else `"New provider"`.
- `add_brain() :: {:ok, id}` appends one. `delete_brain(id) :: :ok | {:error, :last}` drops it, its settings and its keys in one write; if it was the default, the first one left becomes the default.
- Every function that takes a secret name also takes a provider id (`"brain_…"`). `Iexcat.Keys.provider/1` maps both to `:brain`.
- `for_session(session) :: map()`: `get/0` with the session's choices laid over it (below), so `brain(settings)` is the conversation's provider with its model and effort.
- `efforts/0` → `[{"", "Model default"}, {"low", "Low"}, {"medium", "Medium"}, {"high", "High"}, {"xhigh", "Extra high"}, {"max", "Max"}]`; `lengths/0` → `[{"short", "Short"}, {"medium", "Medium"}, {"long", "Long"}]`. The Settings component uses these instead of its own list.

**`Iexcat.Sessions`**
- Column `choices :map`, default `%{}`, null false. Shape, every part optional: `%{"brain" => %{"id" => id, "model" => m, "effort" => e}, "answers" => %{"length" => l}, "mouth" => %{"voice_id" => v, "voice_name" => n} | %{"groq_voice" => v}, "memory" | "search" => %{"enabled" => false}}`. A `"brain"` choice whose id is gone is ignored whole.
- `choose(session_id, field, value) :: :ok | {:error, :invalid}`, read and written in one immediate transaction, `updated_at` untouched, then `{:workspace_changed}`:
  - `"provider"`: an id in `brain_ids`; replaces the whole `"brain"` choice, so that provider's own model and effort apply.
  - `"model"` (not blank) and `"effort"` (in `efforts/0`; `""` is stored as nil): added to the `"brain"` choice with the id in use.
  - `"length"`: in `lengths/0`. `"voice"`: `%{"voice_id" => _, "voice_name" => _}` or `%{"groq_voice" => _}`.
  - `"provider"` and `"model"` also drop the `"memory"` and `"search"` choices.
- `clear_choices(session_id) :: :ok`.

**`Iexcat.Brain`**
- `config(brain) :: config()` builds `%{id:, format:, base_url:, api_keys:, model:}` from `Settings.brain/2`. It replaces the copies in the session server and the Settings component. Key rotation remembers the working key under `config[:id]` (default `"brain"`).
- `test_connection(config, effort \\ nil)` sends the effort.

**`Iexcat.Catalog`**: `brain_models(brain)` and `brain_models(brain, key)` take the provider map.

**Session server and compactor**: every `Settings.get()` that starts a turn, a reply, a delivery or a compaction becomes `Settings.for_session/1`; the Brain comes from `Settings.brain(settings)`. When the model refuses tools, the conversation remembers which Brain refused (`choices["no_tools"]`), and memory and search are off in it while it uses that Brain. Settings never change. When an answer to a search starts being read, broadcast `{:telling, search_id}` on `"session:<id>"`, after the state.

**`Iexcat.Voice.Prompt`**: `system/4` takes `length:` (default `"short"`). The length rule is its own section, `## Answer length`, after the summary and before `## Right now`, for voice, text and deliveries. Remove what it replaces: "short," in the voice intro, "concise" in the text intro, "in a few short sentences" in the delivery rule.

The wording is in `prompt.ex`: about 30, 75 and 215 words, with the user's own request for more or less coming first (reworded after measuring it on several models).

**One search per thing**: reword the search rule in `Prompt` and the `queries` description in `Tools` so that one thing asked is one query, with no second query that rewords, checks or widens the first.

**Tests**: provider add, edit, delete (also the default, also the last) and keys per provider; `for_session` with no choice, a model only, a removed provider; `choose` for each field and each refusal; a turn uses the conversation's provider, key, model and effort (FakeBrain); tools refused under a choice leaves Settings alone; the length rule in each mode; `{:telling, id}`; the effort in the connection test.

## Task 2: Settings (`settings_component.ex`, the `.settings-panel` CSS)

- Brain section: a row of chips `#brain-list`, one per provider (`#brain-pick-<id>`, `aria-pressed` for the one shown, a small "Default" mark), then `#brain-add` "Add provider". The component shows one provider at a time (`brain_view`, at first the default). Everything in the section, keys included, acts on that one. A provider added is shown at once.
- A Name field above the format, optional, placeholder = the label. `#brain-default` "Make default" when it isn't. `#brain-remove` "Remove provider" when there are two or more, with `data-confirm`.
- `#brain-refresh` "Refresh list" beside the Model label: `Catalog.refresh(:brain_models)`, then loads the list again; it says "Refreshing…" meanwhile.
- A result that arrives for a provider no longer shown changes nothing in what is shown.
- Efforts from `Settings.efforts/0`. "Test connection" passes the effort.
- A section "Answers" after Brain: a segmented control for `["answers", "length"]`, with a hint that gives the spoken time: about 10 seconds, half a minute, a minute and a half.
- The Brain and Answers hints say that a conversation can pick its own in the menu.
- `#settings-backdrop`: a `<.link patch={@close_to}>` behind the panel, over everything else, hidden from the accessibility tree and the tab order. A slight dim that fades in. Nothing under it can be clicked.
- The page's scrollbars get `scrollbar-color` from the tokens (thumb `--line-hi`, clear track), set once on `html`.

## Task 3: The menu (`app_live.ex`, `app_live.html.heex`, `audio_devices.js`, menu CSS)

- `#device-toggle` and `#device-panel` keep their ids and their open/close behaviour; the label becomes "Menu". The panel is rendered by LiveView except the part with the microphone and speaker, which stays `phx-update="ignore"`. Patches must not close the panel or the Advanced part.
- One form `#choices-form`, `phx-change="choose"`: selects `#choice-provider`, `#choice-model`, `#choice-effort`, radios for the length `#choice-length`; `#menu-advanced` toggles `#menu-voice` with `#choice-voice` and the play button. Only the field in `_target` is saved, with `Sessions.choose/3`.
- Opening the menu loads the model list and the voices with `start_async` (both cached for 6 hours by `Catalog`); a select shows its current value until then, and the current value always stays in the list. A provider change loads its models. A list that can't load leaves the current value and one quiet line.
- Voices: for ElevenLabs `Catalog.elevenlabs_voices/0`, with `preview_url` for the button; for Groq `Groq.voices(model)`, no button. The `.VoicePreview` hook moves to `assets/js/voice_preview.js` and both places use it.
- Below the first group, one quiet line: "For this conversation only", with `#choices-reset` "Use defaults" when there are choices.
- `direction/1` and everything else on the main screen that reads the Brain use the conversation's settings. Another tab on the same conversation follows through `sync/1`.
- Phone: the panel fits a 375 × 667 screen or scrolls inside itself; selects at 16 px.

## Task 4: The search bar and Activity (`workspace_components.ex`, `app_live*`, `voice_hook.js`, search and pane CSS)

- `#search-bar`, under the caption, a button that opens Activity: a row of segments `#seg-<id>` (3 px high, equal widths, `is-running`, `is-ready`, `is-failed`, `is-telling`), then one line `#search-line`. Not there when no search is running or waiting. Same height for 1 or 10 searches.
- A running segment fills with a CSS transition from 0 to 90 % over about 5 seconds, slowing down; ready fills the rest in about .35 s; the one being told is ember and pulses softly; failed is dim. A patch must not restart a running fill. Reduced motion: no pulse.
- The line: the query being told, then " · 2 ready, 1 searching" for the rest; one search alone: "Searching: <query>"; otherwise "2 searching, 1 ready, 1 failed" without the zeros. With voice off and something ready it ends in " · turn on voice to hear it" ("them" for several).
- `searches` becomes a plain assign of `%{id, query, status}` (counts are needed, and a stream has none), plus `telling` (set by `{:telling, id}`, cleared by the states `:idle` and `:listening`).
- Tab "Transcript" becomes "Activity" (label, titles, the phone's button and sheet); its internal names stay. On top, `#searches`: one line per search with its state in words, "Tell me now" (`data-read`) when it is waiting and not being told, and × (`data-cancel`). Below, the conversation; tool calls are quiet lines with a small icon instead of ember text. The pane opens at the newest message.
- `#search-bar` pushes `show_activity`: the Activity tab, with the right pane opened if it is closed; on a phone the sheet opens.
- The `Voice` hook listens for `data-read` and `data-cancel` outside `#talk` too. Shortcuts keep working after a click on them.
- Delete the old list's CSS and code that nothing uses any more.

## Then

Merge the three branches into `feat/brain-menu`, measure the prompts, review, smoke test in Ego Lite, update the README.
