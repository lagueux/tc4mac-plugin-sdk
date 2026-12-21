# Changelog

## 3.1.1

Patch release aligning the SDK with macOS's `.tc4mplugin` plugin bundle
extension cutover. 100% source- and API-compatible with `3.1.0` — the wire
protocol (`PluginWire.sdkVersion == 2`) and every public Swift declaration
are unchanged, and `Sources/TCPluginSDK` matches `lagueux/tc4mac`
(`a10a2fd4`) byte for byte.

### Changed

- Adopted the `.tc4mplugin` macOS plugin bundle extension (replacing the
  previous macOS bundle extension). `tc4mac` drops the old extension with
  no fallback, so plugin authors must rename or rebuild bundles as
  `<id>.tc4mplugin`.
- Lowered the install-time manifest `id` length limit in
  `PluginManifest.validationIssue(for: .installation)` from 246 to 244
  UTF-8 bytes so `<id>.tc4mplugin` fits within one 255-byte path component.
  Already-installed plugins (`validationIssue(for: .installed)`) retain the
  permissive nonempty-`id` rule unchanged.
- Updated SDK doc comments and `README.md` for `.tc4mplugin` and `3.1.1`.

### Added

- `PluginManifestIDLengthTests` covering the 244-byte install acceptance
  bound, 245-byte install rejection, permissive `.installed` validation,
  and multi-byte UTF-8 / empty-`id` boundaries.
- `PluginSDKSurfaceTests.wireSDKVersionRemainsTwo` pinning
  `PluginWire.sdkVersion == 2` across the bundle extension cutover.

## 3.1.0

Additive release adding negotiated keep-alive and cancellation support to
`viewer.render`. 100% source-compatible with 3.0.0 (existing 2-arg
`ViewerPlugin` conformers continue to build unchanged via the default
forwarding extension). The wire protocol is unchanged
(`PluginWire.sdkVersion == 2`), and `Sources/TCPluginSDK` again matches the
SDK tc4mac builds against byte for byte.

### Added

- `ViewerPlugin.render(fileAt:options:services:)` with a default extension
  forwarding to `render(fileAt:options:)`, resolving the 3.0.0 limitation
  where `viewer.render` had no keep-alive route. When the host grants
  `.singleReplyKeepAlive`, reporting progress through
  `services.progress?.report(_:)` emits non-final keep-alive frames that
  extend the `viewer.render` inactivity deadline and returns `false` once
  the host cancels.
- `PluginServer` now passes `makeServices(requestID:)` to `viewer.render`
  alongside `archive.extract` and `archive.pack`, tagging negotiated
  keep-alive frames with the exact request id and cancelling the render task
  when the host sends a `cancel` frame.
- SDK contract and `PluginServer` dispatch tests covering 3.0 default
  forwarding, 3.1 progress reporting and cancellation, negotiated vs.
  unnegotiated keep-alive gating, wire `cancel`, and concurrent
  `viewer.render` request-id binding.

### Known limits

- `PluginProgress.source` is required, so a plugin cannot send a keep-alive
  without a source through the SDK, although the wire allows every
  `PluginPayload.Progress` field to be absent.

## 3.0.0

The public SDK now matches the SDK tc4mac builds against. The wire protocol
is unchanged (SDK 2, the same frames byte for byte), so plugins already
compiled against 2.x keep loading in tc4mac. Source code written against
2.x needs the changes below to build against 3.0.0.

### Added

- `PluginServer`: the out-of-process runtime. It reads frames from standard
  input, performs the `hello` handshake, dispatches requests concurrently to
  your `FileSystemPlugin`, `PackerPlugin`, `ViewerPlugin` and
  `ContentProvider`, writes the replies, handles `cancel`, and cleans up at
  end of input. A plugin no longer carries its own framing loop.
- Keep-alive and cancel host services (SDK 2): `PluginWire.HostServices`
  with `.singleReplyKeepAlive` (bit `1`) and `.requestCancellation` (bit
  `2`), `PluginWire.HostHello`, `PluginWire.Method.cancel`,
  `PluginPayload.Cancel`, `PluginPayload.Progress`, and the
  `PluginProgressReporting` protocol. `PluginServer` sends keep-alive frames
  only when the host granted bit `1`.
- Capability protocols: `WritableFileSystemPlugin`,
  `DeletableFileSystemPlugin`, `DirectoryCreatingFileSystemPlugin`,
  `RenamableFileSystemPlugin`, `ResumableFileSystemPlugin`,
  `WritablePackerPlugin`.
- `PluginManifest.executable`, manifest validation
  (`validationIssue(...)`, `PluginManifestValidationIssue`) and
  `HostVersion(exactly:)`.
- `SamplePluginMemoryFS`, a complete sample plugin built on `PluginServer`.
  Opening its `/slow.bin` reports progress through the granted services,
  so it sends keep-alives only when the host advertises bit `1`, and stops
  with `PluginError.cancelled` on a host `cancel`; tests run the sample as a
  child process to prove both.
- The SDK test suite (golden wire frames included).

### Known limits

- `viewer.render` has no keep-alive route: `ViewerPlugin.render` receives
  no `PluginHostServices`, so a render cannot extend its deadline even when
  the host grants `.singleReplyKeepAlive`. Planned for 3.1.
- `PluginProgress.source` is required, so a plugin cannot send a keep-alive
  without a source through the SDK, although the wire allows every
  `PluginPayload.Progress` field to be absent.

### Changed

- `PluginHostServices` is a struct built from the handshake, not a protocol
  the host implements: `granted`, `progress` (nil unless keep-alive was
  granted), `supportsCancellation`, `require(_:)`, `.none`.
- `capabilities` on `FileSystemPlugin` and `PackerPlugin` is derived from
  the protocols a type adopts.
- `PackerOptions.init(savePaths:compressionLevel:)`.

### Removed

- `XPCContentProvider`, its XPC protocol and `FieldDescriptorDTO`, and
  `PluginWire.Method.execute` (`fs.execute`): never used by tc4mac.
- From `FileSystemPlugin`: `execute(_:on:)`, `operationWillBegin`,
  `operationDidEnd`, and the types `PluginExecVerb`, `PluginExecResult`,
  `PluginOperation`; capability bits `.session`,
  `.ownConnectionPerTransfer`, `.backedByLocalFiles`.
- From `PackerPlugin`: `canHandle(fileAt:)`, `delete(_:from:services:)`,
  `nextVolume(after:)`; capability bits `.modify`, `.delete`,
  `.multipleFiles`, `.options`, `.detectByContent`, `.searchable`,
  `.encrypt`, `.solid`, `.multiVolume`; `PackerOptions.moveFiles` and
  `.encrypt`; `ArchiveEntryHeader.posixPermissions`.
- From `ViewerPlugin`: `thumbnail(forFileAt:maxSize:prefix:)`; the default
  implementations of `priority(forFileAt:prefix:)` (which declined) and
  `render(fileAt:options:)` (which threw), so every viewer must now
  implement both; `ViewerContent.richText`; `ViewerOptions.fitToWindow`,
  `.fitLargerOnly`, `.center`.
- `PluginHostServices.log`, `request` and `secret`, and the types
  `PluginLogEvent`, `PluginPrompt`, `PluginSecretOperation`.

### Migrating from 2.x

1. Update the dependency: `.package(url: "https://github.com/lagueux/tc4mac-plugin-sdk.git", from: "3.0.0")`.
2. Replace your hand-written framing loop in `main.swift` with
   `await PluginServer(id: ..., displayName: ..., fileSystem: ..., packer: ..., viewer: ..., content: ...).run()`.
   Delete your own `hello`, frame reading and dispatch code.
3. Change `connect(services: any PluginHostServices)` to
   `connect(services: PluginHostServices)`, and the `services:` parameter
   of `extract` and `pack` the same way. Report progress through
   `services.progress?.report(...)`; when it returns `false`, stop and throw
   `PluginError.cancelled`. Call `log`, `request` or `secret` nowhere: they
   are gone and tc4mac never answered them.
4. Stop declaring `capabilities` by hand. Adopt the protocol for each write
   you support instead: `openWrite` → `WritableFileSystemPlugin`, `delete` →
   `DeletableFileSystemPlugin`, `makeDirectory` →
   `DirectoryCreatingFileSystemPlugin`, `rename` →
   `RenamableFileSystemPlugin`, `probe` → `ResumableFileSystemPlugin`,
   `pack` → `WritablePackerPlugin`. Read-only plugins adopt nothing extra.
5. Delete implementations of removed members (`execute`,
   `operationWillBegin`, `operationDidEnd`, `canHandle`, `nextVolume`,
   packer `delete`, `thumbnail`). A viewer that relied on the old default
   `priority` or `render` (for example a thumbnail-only viewer) must now
   implement both: return `.decline` from `priority` for files it does not
   handle, and throw from `render` to leave Lister on its built-in view. Replace `ViewerContent.richText` with
   `.html` or `.text`. Drop removed option and capability bits from your
   code.
6. If you used `XPCContentProvider`, serve the provider through
   `PluginServer(content:)` instead.

## 2.0.0

File bytes are pulled in bounded chunks (`fs.openRead` / `fs.readChunk`,
`fs.openWrite` / `fs.writeChunk` / `fs.commitWrite` / `fs.abortWrite`),
replacing SDK 1's whole-file `fs.read` / `fs.write`.
