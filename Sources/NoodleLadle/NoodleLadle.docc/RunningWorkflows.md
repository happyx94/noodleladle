# Running workflows

Load an exported workflow, change its inputs, run it and save the outputs.

## Overview

### Add the package

```swift
.package(url: "https://github.com/happyx94/noodleladle", from: "0.1.1")
```

Then add the `NoodleLadle` product to your target.

### Export the workflow

In ComfyUI, use **Workflow > Export (API)**. The regular save format is for the editor and the server won't run it,
so ``Workflow`` rejects it with a hint.

### Change inputs

Node ids are strings from the exported file. Set inputs by id, or look the node up by class or by title so you don't
hard-code ids. Titles come from `_meta.title`, so renaming a node in the editor gives it a stable handle.

```swift
var workflow = try Workflow(json: Data(contentsOf: URL(fileURLWithPath: "workflow_api.json")))
workflow = try workflow
    .setting("text", to: "a lighthouse at dusk, oil painting", on: "6")
    .setting("seed", to: 42, on: "3")

if let sampler = workflow.nodes(ofClass: "KSampler").first {
    workflow = try workflow.setting("steps", to: 30, on: sampler)
}
```

### Run it

``ComfyUIClient/run(_:promptID:front:extraData:pollInterval:isolation:onEvent:)`` queues the prompt, follows it over
its own websocket and returns the history entry when it finishes. If the socket can't connect or drops, it polls
`/history` instead.

```swift
let comfy = try ComfyUIClient(baseURL: URL(string: "http://127.0.0.1:8188")!)
let result = try await comfy.run(workflow) { event in
    if case .progress(_, let node, let value, let max) = event {
        print("\(node ?? "?"): \(value)/\(max)")
    }
}
for output in result.files("images") {
    try await comfy.view(output.file).write(to: URL(fileURLWithPath: output.file.filename))
}
```

If the task is cancelled or your callback throws, the prompt is cancelled on the server: with the jobs API's
cancel call on ComfyUI 0.26.0 and newer, otherwise by removing it from the queue, or interrupting it if it's
already running. To cancel a prompt you didn't start with `run`, use ``ComfyUIClient/cancelPrompt(_:)``.

If the queue request failed or was cancelled before its answer came back, the server may still get the prompt a moment later.
Cleanup then looks for it at about 0.3s and again at about 0.6s or later. A prompt that arrives after that can
still run, so check ``ComfyUIClient/queue()`` or ``ComfyUIClient/history(promptID:)`` with its id if that matters.
On servers from 0.3.57 on, an interrupt that didn't take is sent again while the prompt still shows as running.

### Handle failures

`run` throws ``PromptRejected`` when validation fails, with the errors for each node. It throws ``ExecutionFailed``
when a node fails, ``ExecutionInterrupted`` when the prompt is interrupted and ``PromptLost`` if the prompt leaves
the queue without a history entry.

```swift
do {
    _ = try await comfy.run(workflow)
} catch let rejected as PromptRejected {
    print(rejected)
}
```

### Upload images

The server can rename an upload when a file with that name exists, so use the returned ``FileRef``:

```swift
let ref = try await comfy.uploadImage(png, filename: "cat.png")
let withImage = try workflow.setting("image", to: ref.inputPath, on: "10")
```

### Follow events yourself

``ComfyUIClient/events()`` is an `AsyncThrowingStream` of ``ComfyEvent``. The server keeps one socket per client id,
so iterate it once per client. New event cases can show up in minor releases, so keep a `default` branch.

```swift
for try await event in comfy.events() {
    switch event {
    case .executing(_, let node?, _): print("running node \(node)")
    case .executionError(let failure): print(failure)
    default: break
    }
}
```

On Linux the websocket needs a libcurl with WebSocket support (8.11 or newer). Without it, `events()` throws
`URLError(.unsupportedURL)` and `run` falls back to polling, so it still returns the result.
