# ``NoodleLadle``

Queue ComfyUI workflows, follow their progress and download the results.

## Overview

NoodleLadle talks to the server API that a self-hosted [ComfyUI](https://github.com/Comfy-Org/ComfyUI) install serves
on port 8188. It uses async/await, builds in Swift 6 language mode, has no dependencies and runs on Apple platforms
and Linux.

```swift
import NoodleLadle

let comfy = try ComfyUIClient(baseURL: URL(string: "http://127.0.0.1:8188")!)
let workflow = try Workflow(json: Data(contentsOf: URL(fileURLWithPath: "workflow_api.json")))
let result = try await comfy.run(workflow)
```

Unofficial. Not affiliated with or endorsed by Comfy Org.

## Topics

### Essentials

- <doc:RunningWorkflows>
- ``ComfyUIClient``
- ``Workflow``

### Results and files

- ``HistoryEntry``
- ``OutputFile``
- ``FileRef``
- ``QueuedPrompt``

### Events

- ``ComfyEvent``
- ``StatusMessage``

### Jobs

- ``Job``
- ``JobPage``
- ``JobsQuery``
- ``JobStatus``
- ``JobSort``

### Queue and server

- ``QueueState``
- ``QueueItem``
- ``SystemStats``
- ``Device``

### Errors

- ``PromptRejected``
- ``ExecutionFailed``
- ``ExecutionInterrupted``
- ``PromptLost``
- ``ComfyHTTPError``
- ``UnexpectedResponse``
- ``InvalidBaseURL``
- ``JobsUnsupported``
- ``InvalidJobID``
- ``UserFileNotFound``
- ``UserFileExists``
- ``InvalidUserPath``
- ``InvalidSettingID``
- ``CancelPromptsFailed``
- ``WorkflowError``

### Supporting types

- ``JSONValue``
- ``UserFile``
- ``CredentialStrippingRedirectDelegate``
