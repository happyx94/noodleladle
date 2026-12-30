# Changelog

## 0.6.0

- `modelMetadata(in:filename:)` reads the metadata block of a `.safetensors` model file through `/api/view_metadata`.
  Values that aren't strings come back as JSON text. A missing file, a name that doesn't end in `.safetensors` or a
  file without metadata throws a 404 `ComfyHTTPError`.
- A new integration test reads a small fixture model from `models/loras` on a real ComfyUI, on Linux and macOS.

## 0.5.0

- Saved workflows and other user data files: `userFiles(in:recursive:)` lists a folder such as `workflows` and returns
  paths you can pass straight back; `readUserFile(_:)`, `writeUserFile(_:data:overwrite:)`,
  `moveUserFile(_:to:overwrite:)` and `deleteUserFile(_:)` work on single files. Write and move don't replace an
  existing file unless `overwrite` is true. A missing file throws `UserFileNotFound`, a refused overwrite
  `UserFileExists`; both carry the `ComfyHTTPError`. An empty path, `.`, `..` or one starting with `/` throws
  `InvalidUserPath`. Moving onto an existing folder needs `overwrite`, like moving onto a file.
- Web app settings: `settings()`, `setting(_:)`, `setSetting(_:to:)` and `setSettings(_:)`. An empty id throws
  `InvalidSettingID`.
- Two new integration tests cover both against a real ComfyUI on Linux and macOS, including a path with a space and a
  non-ASCII letter, overwrites, refused overwrites and a path outside the user folder.

## 0.4.3

- Transport errors no longer carry a password from the base URL. URLSession puts the full request URL into the
  `URLError` it throws (the failing URL, the underlying error, sometimes the message), so a base URL like
  `https://user:pass@host/comfy` leaked `pass` into logs. The password is now replaced with `REDACTED` there and in
  websocket errors. The error keeps its type and code. Free text in the error is cleaned too, for passwords of 4 or
  more characters; the URLs are cleaned regardless.

## 0.4.2

- `InvalidBaseURL`'s description no longer repeats the URL, which could hold a password or a `?token=`. The `url`
  property still has the URL as passed.

## 0.4.1

- Redirects with a relative `Location` now resolve against the URL that sent them. On Linux and Android,
  Foundation resolved them against the server root, so a server behind a path prefix (say `/comfy`) that answered
  `Location: next` sent the client to `/next` instead of `/comfy/.../next`. Absolute locations are left to the system.
  Apple platforms already did this right.
- New redirect test for a relative redirect behind a prefix.

## 0.4.0

- New `cancelPrompts(_:)` cancels several prompts and returns the ids that had something to cancel.
  Each id goes through `cancelPrompt(_:)`, pending prompts first in run order and a running one last,
  so stopping one doesn't hand the worker to another prompt from the list. It doesn't use
  `POST /api/jobs/cancel`, since that call only reports whether any id was cancelled. A failed request
  throws the new `CancelPromptsFailed`, with the ids cancelled before it.
- New integration test runs `cancelPrompts(_:)` against a real ComfyUI on both paths.

## 0.3.0

- New `cancelPrompt(_:)` stops a pending or running prompt on any server. On ComfyUI 0.26.0 and newer
  it uses `POST /api/jobs/{id}/cancel`, which the server checks and acts on in one step, so it can't
  hit another prompt that started in between. Older servers get a queue delete plus an interrupt by
  id, only if `/api/queue` lists the prompt as running. On servers that check the id (0.26.0 on,
  or 0.3.57 on with the older calls) it waits for a running prompt to stop, resending the cancel
  meanwhile, for up to about 5s.
- `run`'s cleanup now uses the same jobs cancel call when the server has it, resent while the prompt
  is still listed as running. Older servers get the same calls as before.
- New integration tests run `cancelPrompt(_:)` against a real ComfyUI on both paths, and the late queue
  request test now covers both too.

## 0.2.1

- Core calls now use the `/api` paths (`/api/prompt`, `/api/queue`, `/api/history`, `/api/view` and
  the rest). ComfyUI 0.50.0 deprecates the unprefixed routes and logs a warning for each one used.
  Every tagged ComfyUI release (0.0.1 on) serves `/api`. On a server or proxy that only answers the old
  paths, the first 404 makes the client check `/system_stats`, then it stays on the old paths. A 404
  for something that's really missing costs one check when the server answers it clearly; an unclear
  answer (a proxy asking for auth, a login page) is checked again on the next 404. The websocket stays
  at `/ws`.
- `viewURL(_:)` now returns an `/api/view` URL.
- CI fails if the server logs an unprefixed-route warning during the integration tests.

## 0.2.0

- Jobs API: `jobs(_:)` lists queued, running and finished prompts with status and workflow filters, sorting
  and paging; `job(_:)` gets one job with its outputs; `cancelJob(_:)` and `cancelJobs(_:)` cancel jobs
  whatever state they're in. Needs ComfyUI 0.6.0 (list and get) or 0.26.0 (cancel). Older servers throw
  `JobsUnsupported`; only the jobs API's own "Job not found" makes `job(_:)` return nil.
- CI runs the jobs API against a real ComfyUI on Linux and macOS.
- CI runs the tests on an Android emulator (x86_64, API 28, Swift 6.4.4), including the local
  test server cases. Before, Android was build only.
- The Android test build treats warnings as errors too.
- The Android job boots a fresh emulator each run instead of restoring a cached snapshot, which
  had started to hang or fail before the tests ran.
- The Android emulator tests moved out of CI into their own workflow that runs on release tags and
  by hand, and the emulator boot is retried up to three times. CI still builds the library and the
  tests for Android on every push and PR.

## 0.1.1

- When the queue request fails or is cancelled before its answer comes back, cleanup now waits a moment and checks the queue twice, so a prompt that lands late is still removed or interrupted.
- On servers that honor `prompt_id` on `/interrupt` (0.3.57 and later), cleanup resends the interrupt while the prompt still shows as running, for about 5 seconds. An interrupt sent just as a prompt starts can be dropped. Older servers still get a single interrupt.
- All of cleanup now fits in about 10 seconds even when the server stops answering. A 4xx answer to the queue request gets one quick round, since the prompt was turned away.
- Integration test for a prompt that reaches the server after cleanup's first check.
- The integration tests' request gate now calls back on the loading thread's run loop on macOS, as URLProtocol expects.
- DocC catalog with a getting started article and grouped API pages, for the hosted docs on Swift Package Index.
- Doc comment fixes so the docs build without warnings.
- Integration tests for cancelling `run` against a real ComfyUI: while running, while pending behind another prompt, interrupted by someone else, an `onEvent` error, cancels around the moment the queue answer comes back, and a queue answer lost to a dropped connection. They run on the websocket and the history polling path where available. The tests use a small sleep node in `testdata/comfyui`.

## 0.1.0

First release.

- `ComfyUIClient`: queue, run and wait, queue and history management, interrupt, `/view` downloads, image and mask uploads, `object_info`, `system_stats`, models and `free`.
- `ComfyEvent` websocket events as an `AsyncThrowingStream`, including binary previews and progress text.
- `Workflow` for API-format workflows with value-type input edits and lookup by class or title.
- Headers you pass are dropped on cross-origin redirects.
