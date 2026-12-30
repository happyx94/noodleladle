# noodleladle

[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fhappyx94%2Fnoodleladle%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/happyx94/noodleladle)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fhappyx94%2Fnoodleladle%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/happyx94/noodleladle)

Swift client for a self-hosted [ComfyUI](https://github.com/Comfy-Org/ComfyUI) server. Queue a workflow, follow its progress over the websocket, then download the outputs. async/await, Swift 6 language mode, no dependencies. Runs on Apple platforms, Linux and Android.

Unofficial. Not affiliated with or endorsed by Comfy Org. For Comfy Cloud, use Comfy Org's own SDK. This one talks to the server API that a ComfyUI install serves on port 8188. It's the Swift sibling of [noodlepot](https://github.com/happyx94/noodlepot) (Kotlin), [noodlewok](https://github.com/happyx94/noodlewok) (Go) and [noodlebowl](https://github.com/happyx94/noodlebowl) (Rust).

```swift
.package(url: "https://github.com/happyx94/noodleladle", from: "0.6.0")
```

Then add the `NoodleLadle` product to your target.

## Run a workflow

Export the workflow from ComfyUI with **Workflow > Export (API)**. The regular save format is for the editor and the server won't run it.

```swift
import NoodleLadle

let comfy = try ComfyUIClient(baseURL: URL(string: "http://127.0.0.1:8188")!)

let workflow = try Workflow(json: Data(contentsOf: URL(fileURLWithPath: "workflow_api.json")))
    .setting("text", to: "a lighthouse at dusk, oil painting", on: "6")
    .setting("seed", to: 42, on: "3")

let result = try await comfy.run(workflow) { event in
    if case .progress(_, let node, let value, let max) = event { print("\(node ?? "?"): \(value)/\(max)") }
}

for out in result.files("images") {
    try await comfy.view(out.file).write(to: URL(fileURLWithPath: out.file.filename))
}
```

`run` opens its own websocket, queues the prompt, waits for it to finish and returns the history entry. If the socket can't connect or drops it polls `/history` instead. It throws `PromptRejected` when validation fails (with the per-node errors), `ExecutionFailed` when a node fails, `ExecutionInterrupted` when the prompt is interrupted and `PromptLost` if the prompt vanishes from the queue without history. If the call ends early (the task is cancelled, or your callback throws) the prompt is cancelled on the server: with the jobs API's cancel call on ComfyUI 0.26.0 and newer, otherwise by removing it from the queue or interrupting it. If the queue request itself failed or was cancelled before its answer came back, cleanup looks for the prompt twice (at about 0.3s and again at 0.6s or later), since it may still be on its way to the server. On servers from 0.3.57 on, which only stop the prompt you name, an interrupt that didn't take is sent again for about 5 seconds.

Node ids are strings from the exported file. When you don't want to hard-code them, `nodes(ofClass: "KSampler")` and `nodes(titled: "Positive")` look them up. Titles come from `_meta.title`, so renaming a node in the editor gives it a stable handle. Seeds up to `UInt64.max` keep their exact value.

## Images in

```swift
let ref = try await comfy.uploadImage(pngData, filename: "cat.png")
let w = try workflow.setting("image", to: ref.inputPath, on: "10")   // a LoadImage node
```

The server can rename the upload when a file with that name exists, so use the returned ref. `inputPath` includes the subfolder when there is one. `uploadMask` uploads a mask for an image already on the server; if that image doesn't exist the server still answers 200 but writes nothing.

## Events

`events()` is an `AsyncThrowingStream<ComfyEvent, Error>`. The socket opens when you start iterating and closes when the stream is dropped or the task is cancelled. The server keeps one socket per client id and a second one silently takes over, so iterate it once per `ComfyUIClient`. `run` uses a separate id and doesn't clash. New event cases may show up in minor releases, so keep a `default` branch.

```swift
for try await e in comfy.events() {
    switch e {
    case .executing(_, let node?, _): print("running node \(node)")
    case .preview(let mime, let data, _, _): showPreview(data, mime)
    case .executionError(let failure): print(failure)
    default: break
    }
}
```

The server sends prompt events to the socket whose client id queued the prompt. Prompts queued through the same client (or one with the same `clientID`) show up there. Messages the library doesn't model yet arrive as `.unknown` with the raw data.

## Other calls

Core calls go to the `/api` paths (`/api/prompt`, `/api/queue` and so on), which every tagged ComfyUI release serves; ComfyUI 0.50.0 deprecates the unprefixed copies. On a server or proxy that only answers the old paths, the first 404 makes the client check `/system_stats` and use the old paths from then on. `viewURL(_:)` returns an `/api/view` URL until then. The websocket stays at `/ws`, which isn't deprecated.

| Call | Endpoint |
| --- | --- |
| `queuePrompt(_:)` | `POST /api/prompt` |
| `queue()`, `deleteFromQueue(_:)`, `clearQueue()` | `/api/queue` |
| `interrupt(promptID:)` | `POST /api/interrupt` |
| `cancelPrompt(_:)`, `cancelPrompts(_:)` | `POST /api/jobs/{id}/cancel`, or `/api/queue` and `/api/interrupt` on older servers |
| `history(maxItems:offset:)`, `history(promptID:)`, `deleteHistory(_:)`, `clearHistory()` | `/api/history` |
| `view(_:)`, `download(_:to:)`, `viewURL(_:)` | `GET /api/view` |
| `uploadImage(...)`, `uploadMask(...)` | `/api/upload/image`, `/api/upload/mask` |
| `objectInfo()`, `objectInfo(nodeClass:)` | `/api/object_info` |
| `systemStats()` | `/api/system_stats` |
| `modelFolders()`, `models(in:)`, `modelMetadata(in:filename:)`, `embeddings()` | `/api/models`, `/api/view_metadata`, `/api/embeddings` |
| `free(unloadModels:freeMemory:)` | `POST /api/free` |
| `jobs(_:)`, `job(_:)`, `cancelJob(_:)`, `cancelJobs(_:)` | `/api/jobs` |
| `userFiles(in:recursive:)`, `readUserFile(_:)`, `writeUserFile(_:data:overwrite:)`, `moveUserFile(_:to:overwrite:)`, `deleteUserFile(_:)` | `/api/userdata` |
| `settings()`, `setting(_:)`, `setSetting(_:to:)`, `setSettings(_:)` | `/api/settings` |

Responses that vary a lot between servers and custom nodes (`objectInfo`, history `raw`, node outputs) come back as `JSONValue` instead of fixed types.

## Cancelling a prompt

```swift
let cancelled = try await comfy.cancelPrompt(promptID)
```

`cancelPrompt(_:)` stops a prompt whether it's waiting or running, on any server. It uses the jobs API's cancel call where the server has it (0.26.0 on). Older servers get a queue delete plus an interrupt by id, which only stops that prompt from 0.3.57 on. A 404 or 405 from the jobs call (for a UUID prompt id) switches the client to the older calls for good. On servers that check the id, a running prompt is waited on: the call returns once the server no longer lists it as running, resending the cancel meanwhile, for up to about 5s. A node that never checks for interrupts can make it take the full 5s. A finished or unknown id gives `false`, not an error. An error doesn't mean nothing was cancelled, since a later step can fail after an earlier one went through. To stop a prompt started with `run`, cancel its task instead; it cleans up the same way.

To cancel several at once:

```swift
let cancelled = try await comfy.cancelPrompts(ids)
```

`cancelPrompts(_:)` returns the ids that had something to cancel. It goes through `cancelPrompt(_:)` for each one, pending prompts first in the order they would run and a running one last, so stopping one doesn't hand the worker to another prompt from the list. ComfyUI's batch call (`cancelJobs(_:)`) only says whether any of them was cancelled, so it isn't used here. It stops at the first failed request and throws `CancelPromptsFailed`, which carries the ids it cancelled before that.

## Jobs

ComfyUI 0.6.0 added a jobs API that lists queued, running and finished prompts in one place, with filters and paging. The job id is the prompt id.

```swift
let page = try await comfy.jobs(JobsQuery(status: [.pending, .inProgress], limit: 20))
for job in page.jobs {
    print(job.id, job.status, job.created as Any)
}

if let job = try await comfy.job(promptID) {  // nil if the server doesn't know the id
    print(job.status, job.files().count)
}

let cancelled = try await comfy.cancelJob(promptID)
```

`job(_:)` adds outputs for finished jobs, and `files()` lists them like a history entry does. `cancelJob(_:)` and `cancelJobs(_:)` interrupt a running job or take a pending one off the queue; a finished or unknown id gives `false`, not an error. `cancelJobs(_:)` only takes lowercase UUIDs, like the server, and checks them before sending (`InvalidJobID`).

Versions: the list and single-job calls need ComfyUI 0.6.0 or newer, the `cancelled` status 0.9.0 (older servers call those jobs failed) and the cancel calls 0.26.0. On an older server the calls throw `JobsUnsupported`. Filtering by `.cancelled` on 0.6 to 0.8 gives a 400 `ComfyHTTPError`.

## Saved workflows and other user files

ComfyUI keeps each user's files in a user data folder on the server: the workflows saved from the web app (under `workflows/`), `comfy.settings.json`, templates and so on. These calls read and write that folder, so you can back up saved workflows, push a workflow into a server's sidebar, or clean up old ones.

```swift
let files: [UserFile]
do {
    files = try await comfy.userFiles(in: "workflows", recursive: true)
} catch is UserFileNotFound {
    files = []  // nothing saved yet; the server makes the folder on the first save
}
for f in files {
    let data = try await comfy.readUserFile(f.path)  // f.path includes "workflows/"
    let dest = backup.appendingPathComponent(f.path)
    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: dest)
}

// Shows up in the web app's workflow sidebar. Throws UserFileExists if the file is
// already there; pass overwrite: true to replace it.
try await comfy.writeUserFile("workflows/portrait.json", data: raw)
```

`moveUserFile(_:to:overwrite:)` renames or moves a file and `deleteUserFile(_:)` removes one. Write and move create missing folders, and neither replaces an existing file unless `overwrite` is set. With `overwrite: true`, moving onto an existing folder puts the file inside it; without it you get `UserFileExists`. Listing or writing creates the parent folders of the path on the server even when the call fails, and listing a path that is a file gives an empty list. Paths are relative to the user folder; an empty one, `.`, `..` or one starting with `/` throws `InvalidUserPath`, and the server refuses paths that lead outside the folder with a 403. A missing file or folder throws `UserFileNotFound`. A proxy that doesn't forward these paths also answers 404, so it ends up there too.

Workflows saved from the web app are in the UI format (nodes and links), not the API format that `run` takes. Use the web app's "Export (API)" for a workflow you want to run from code.

Settings are the web app's settings, keyed by id:

```swift
let palette = try await comfy.setting("Comfy.ColorPalette")  // nil if not set
try await comfy.setSetting("Comfy.ColorPalette", to: "dark")
try await comfy.setSettings(["Comfy.Sidebar.Size": "small"])
```

On a server started with `--multi-user`, ComfyUI picks the user from the `Comfy-User` header, so pass `headers: ["Comfy-User": id]`. Without that flag every request uses the default user. With it, an id the server doesn't know gets an error, not the default user's files.

`setting(_:)` returns nil both for a setting that was never set and one set to null; there's no call to remove a setting. The server rewrites the whole settings file on each save without a lock, so two saves at the same time can lose one change.

A `/` inside a path is sent as `%2F`, the way the web app sends it. Avoid a `%` followed by two hex digits in file and folder names (`50%25.json`, say): ComfyUI decodes those twice. Foundation doesn't expose the HTTP reason phrase, so for a file name the file system refuses (ComfyUI puts "Invalid filename" only there) you get a plain `HTTP 400`.

## Auth and proxies

ComfyUI has no auth of its own. If yours sits behind a reverse proxy that needs a header, pass it:

```swift
let comfy = try ComfyUIClient(
    baseURL: URL(string: "https://example.com/comfy")!,
    headers: ["Authorization": "Bearer \(token)"])
```

The headers go on every request, including the websocket upgrade. A path prefix in the base URL is kept for every call. By default the client makes its own `URLSession` whose delegate drops these headers (and `Authorization`, `Proxy-Authorization` and `Cookie`) when a redirect goes to another scheme, host or port. If you pass your own session, give it a `CredentialStrippingRedirectDelegate` to keep that. `viewURL(_:)` is a plain URL and doesn't carry the headers.

## Linux

Everything works on Linux. The websocket depends on the system libcurl, which Foundation uses for `URLSessionWebSocketTask`, and curl only turned WebSocket support on by default in 8.11. In CI the `swift:6.4` image gets live events and the older `swift:6.0` image doesn't. Where it's missing, `events()` throws `URLError(.unsupportedURL)` and `run` falls back to polling history, so it still returns the result, just without live progress or previews.

## Android

CI runs the unit and redirect tests on an Android emulator for each release. Live events over the websocket aren't tested there yet; if they don't work, `run` falls back to polling history like it does on older Linux images.

## Compatibility

- Swift 6.0 or newer. macOS 13, iOS 16, tvOS 16, watchOS 9, visionOS 1, Linux, Android (Swift SDK for Android).
- Tested in CI against ComfyUI v0.50.0 running on CPU, on Linux (Swift 6.0 and 6.4) and macOS: upload, run, websocket events, download, a rejected prompt, and cancelling a run while it is queued, running, or still waiting for the server's queue answer, with and without the websocket, the jobs API (listing, paging, single jobs and cancelling), `cancelPrompt(_:)` and `cancelPrompts(_:)` on both the jobs API and the older calls, and user data files and settings.

## License

Apache-2.0. ComfyUI is a trademark of Comfy Org.
