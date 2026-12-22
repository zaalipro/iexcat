# Several Brain providers, the menu, answer length and Activity

Approved on 2026-12-22 from a clickable sketch. Keep it small: no new dependency, no new process, one migration (one column).

## What it does

1. **Several Brain providers.** Settings keeps a list. Each has its own name, API format, endpoint, keys, model and thinking effort. Looking at or adding one doesn't switch to it; "Make default" does. The provider saved today is the first in the list, with its key.
2. **Choices per conversation.** The menu on the main screen (the button that opened the audio devices) changes the provider, model, thinking effort, answer length and voice of the open conversation only. A conversation without choices follows the Settings defaults, and a new one always starts from them. "Use defaults" drops the choices. A change counts from the next reply. The microphone and speaker stay per device, as today.
3. **Menu layout.** Rows with the name on the left and the choice on the right: Provider, Model, Thinking, Answers (Short, Medium, Long); a line; Microphone, Speaker; a line; Advanced, closed at first, with the voice and a button that plays its sample.
4. **Settings closes on an outside click.** A quiet backdrop covers the rest of the page, so that click can't also start the microphone.
5. **Refresh list** fetches the endpoint's models again. Only in Settings.
6. **Extra high** (`xhigh`) thinking effort, between High and Max. OpenAI's and Anthropic's APIs both take it, though not for every model, so "Test connection" now sends the chosen effort and shows a refusal.
7. **Answer length.** Short (the default, close to today's replies), Medium and Long, in Settings and in the menu, for spoken, typed and search answers.
8. **Searches.** The main screen shows one thin bar, a segment per search, and one line of text. The Transcript tab becomes Activity: the searches that are running or waiting on top (tell me now, remove), then the conversation with its tool calls. Clicking the bar opens Activity. Tavily reports no progress, so a segment fills by time, slows down, and is full only when the result is there.
9. **One search per thing asked.** The live model ran two searches for every question and gave two answers that disagreed.

## Approaches considered

- *Menu changes the Settings default* (one shared choice): less code, but the user wants a choice to stay in its conversation.
- *A providers table*: more to migrate and join for a list of a few entries. The settings row already holds this kind of data.
- *An expandable list under the bar on the main screen*: the sidebar already shows the conversation's tool calls, so the list goes there and the main screen stays calm.

## Not included

Falling back to another provider when one fails, choices per project, a search field in the model list, Escape to close Settings.
