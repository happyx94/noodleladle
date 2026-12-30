# ``NoodleLadle/ComfyUIClient``

## Topics

### Creating a client

- ``init(baseURL:headers:clientID:session:)``
- ``baseURL``
- ``headers``
- ``clientID``
- ``session``

### Running prompts

- ``run(_:promptID:front:extraData:pollInterval:isolation:onEvent:)``
- ``queuePrompt(_:promptID:front:extraData:partialExecutionTargets:)``
- ``events()``
- ``cancelPrompt(_:)``
- ``cancelPrompts(_:)``
- ``interrupt(promptID:)``

### Queue and history

- ``queue()``
- ``deleteFromQueue(_:)``
- ``clearQueue()``
- ``history(maxItems:offset:)``
- ``history(promptID:)``
- ``deleteHistory(_:)``
- ``clearHistory()``

### Jobs

- ``jobs(_:)``
- ``job(_:)``
- ``cancelJob(_:)``
- ``cancelJobs(_:)``

### Files

- ``uploadImage(_:filename:subfolder:type:overwrite:)``
- ``uploadMask(_:filename:original:subfolder:type:overwrite:)``
- ``view(_:)``
- ``download(_:to:)``
- ``viewURL(_:)``

### User data and settings

- ``userFiles(in:recursive:)``
- ``readUserFile(_:)``
- ``writeUserFile(_:data:overwrite:)``
- ``moveUserFile(_:to:overwrite:)``
- ``deleteUserFile(_:)``
- ``settings()``
- ``setting(_:)``
- ``setSetting(_:to:)``
- ``setSettings(_:)``

### Server info

- ``systemStats()``
- ``objectInfo()``
- ``objectInfo(nodeClass:)``
- ``modelFolders()``
- ``models(in:)``
- ``modelMetadata(in:filename:)``
- ``embeddings()``
- ``free(unloadModels:freeMemory:)``
