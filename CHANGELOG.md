# Changelog

## Unreleased

- DocC catalog with a getting started article and grouped API pages, for the hosted docs on Swift Package Index.
- Doc comment fixes so the docs build without warnings.
- Integration tests for cancelling `run` against a real ComfyUI: while running, while pending behind another prompt, interrupted by someone else, an `onEvent` error, cancels around the moment the queue answer comes back, and a queue answer lost to a dropped connection. They run on the websocket and the history polling path where available. The tests use a small sleep node in `testdata/comfyui`.

## 0.1.0

First release.

- `ComfyUIClient`: queue, run and wait, queue and history management, interrupt, `/view` downloads, image and mask uploads, `object_info`, `system_stats`, models and `free`.
- `ComfyEvent` websocket events as an `AsyncThrowingStream`, including binary previews and progress text.
- `Workflow` for API-format workflows with value-type input edits and lookup by class or title.
- Headers you pass are dropped on cross-origin redirects.
