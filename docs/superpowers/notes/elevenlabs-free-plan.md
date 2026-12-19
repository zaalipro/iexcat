# ElevenLabs on the free plan

Observed on 2026-12-19 with the owner's free-tier key (Task 5).

## Works

- Realtime speech to text with both `scribe_v3_live` and `scribe_v2_realtime`
  (`wss://api.elevenlabs.io/v1/speech-to-text/realtime`, `audio_format=pcm_16000`,
  `commit_strategy=manual`). A commit after silence only returns
  `committed_transcript` with `""`.
- `eleven_v4` through `POST /v1/text-to-dialogue/stream?output_format=pcm_24000`
  with a premade voice.
- Listing models, voices, the shared library and `/v1/user/subscription`.

## Refused

- Speaking with a **library voice** added to the account (category
  `professional`, e.g. "Tara") over the API, before any audio is produced:

  ```
  HTTP 402
  {"detail": {"status": "payment_required",
              "message": "Free users cannot use library voices via the API. Please upgrade your subscription to use this voice."}}
  ```

  `Iexcat.ProviderError` classifies `payment_required` as `:forbidden`, so the
  UI says "ElevenLabs refused this: the key lacks a permission or your plan
  doesn't include it." (Running out of characters is `quota_exceeded` and stays
  `:quota`.) Premade voices work.
