# Cohere (Ears only)

Observed on 2026-12-20 with a made-up key; no real Cohere key yet.

## Verified

- `POST https://api.cohere.com/v1/check-api-key` with a made-up key gives
  HTTP 200 `{"valid":false}`, not 401. GET gives 401.
- Over HTTP/1.1, a POST without Content-Length gives 411 Length Required.
  That is why `Iexcat.Providers.Cohere.check_key/1` sends `json: %{}`: Req
  uses HTTP/1.1, and Mint adds no Content-Length when the body is nil (no
  body at all). An empty `""` body gets `Content-Length: 0` and works.
- `POST /v2/audio/transcriptions` with a made-up key gives 401
  `{"id","message"}` "Incorrect API key provided: ****…0000 …". Auth is
  checked before the body and before routing.
- `language` is required: iexcat sends `auto` for Detect automatically (2.0
  models only). The fields are `model`, `language` and `file` (last). It sends
  no `temperature` or `transcript_mode`.
- Error mapping in `Iexcat.ProviderError`, for the messages in Cohere's error
  docs:
  - 402 "Maximum billing reached…" and "…update your payment method…" are
    classified as `:quota`.
  - The per-minute 429 "You are using a Trial key…" is `:rate_limited`.
  - 498 (deny-listed content) is `:bad_request` and does not rotate keys.

## Not seen yet

- the `{"valid": true}` body;
- the monthly trial 429 wording;
- how Cohere answers `ka`/`ru` (iexcat never sends them);
- whether temperature 0 is accepted;
- whether key checks count toward the trial's 1,000 calls a month (successful
  checks are cached for 6 hours).

## Brain through the compatibility API: not supported yet

- Base URL `https://api.cohere.ai/compatibility/v1`, format OpenAI Chat.
- Likely to fail today: the `openai_chat` adapter always sends
  `stream_options` (`include_usage`). Cohere's docs list it neither as
  supported nor as unsupported, and a third-party guide says it is rejected.
  Untested here.
- `reasoning_effort` accepts only `none` or `high`, so use "Don't send" or
  "High".
- The model list probably won't load (a third-party report says
  `/compatibility/v1` lists no models; untested here); type the model ID.
- Follow-up once a real key is available: if `stream_options` is rejected,
  omit it for Cohere hosts.
