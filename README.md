# tc4mac Plugin SDK

The contract a [tc4mac](https://tc4mac.com) plugin builds against. It depends
only on Foundation — writing a plugin never means taking on the app's
internals.

```swift
.package(url: "https://github.com/lagueux/tc4mac-plugin-sdk.git", from: "3.1.1")
```

## The four kinds of plugin

tc4mac is a native macOS re-creation of Total Commander, and its plugin
categories mirror Total Commander's — with the *capabilities* carried over,
not the Windows binary interfaces. A `.wcx`, `.wfx`, `.wlx` or `.wdx` DLL
cannot load on macOS; these are the native equivalents.

| Protocol | Equivalent | What it adds to tc4mac |
|---|---|---|
| `FileSystemPlugin` | WFX | A browsable location: cloud storage, a device, anything that lists and reads |
| `PackerPlugin` | WCX | An archive format the panel can enter and, if the format allows, write |
| `ViewerPlugin` | WLX | A file type Lister and Quick View can display |
| `ContentProvider` | WDX | Extra columns, searchable fields, and Multi-Rename placeholders |

One plugin may implement several. Writing is opt-in by protocol: a file
system adopts `WritableFileSystemPlugin`, `DeletableFileSystemPlugin`,
`DirectoryCreatingFileSystemPlugin`, `RenamableFileSystemPlugin` or
`ResumableFileSystemPlugin` for each operation it supports, and a packer
that can create archives adopts `WritablePackerPlugin`. The capability bits
sent to tc4mac are derived from the protocols adopted, so they cannot
disagree with the code.

## How a plugin runs

A plugin is an ordinary executable in a `.tc4mplugin` bundle. tc4mac starts it
in its own process and speaks length-prefixed JSON over its standard input
and output (`PluginWire`), so a crash degrades one feature instead of taking
the app down, and a plugin can be written in any language that can read a
pipe.

You do not write that loop. `PluginServer` reads the frames, answers the
`hello` handshake, dispatches each request to your implementation, writes
the replies and cleans up when tc4mac closes the pipe. A plugin's
`main.swift` is one call:

```swift
import TCPluginSDK

await PluginServer(
    id: "com.example.myfs",
    displayName: "My File System",
    fileSystem: MyFileSystem(),
    content: MyColumns()
).run()
```

`Sources/SamplePluginMemoryFS` in this repository is a complete working
example, including a slow read that sends keep-alives and stops on cancel.

The user installs and removes plugins in **Configuration ▸ Plugins**.
Installing is not consenting to run: a plugin starts only once it is also
switched on, and never if its signature cannot be verified.

## Three rules worth knowing before you start

**Adopt only what you can actually do.** A write operation exists only if
you adopt its protocol; a request for one you did not adopt is answered
`notSupported` by `PluginServer`, never sent to your code.

**Progress is also cancellation (keep-alive and cancel, SDK 2 host
services).** At the handshake tc4mac advertises the services it offers in
`HostHello.services`: bit `1` (`PluginWire.HostServices.singleReplyKeepAlive`)
lets a plugin send keep-alive progress frames on a long single-reply request,
each of which extends that request's deadline; bit `2`
(`.requestCancellation`) means tc4mac sends a `cancel` frame for a request
it abandons. `PluginServer` hands you the result as a `PluginHostServices`
in `connect(services:)`, `extract`/`pack`, and
`ViewerPlugin.render(fileAt:options:services:)`. `services.progress` is
present only when keep-alive was granted, and its `report(_:)` returns
`false` once the user cancels; stop and throw `PluginError.cancelled` then.
`PluginServer` also cancels the Swift task of a request named by a host
`cancel`, so check `Task.isCancelled` (or `try Task.checkCancellation()`) in
long loops. A plugin that never reports progress cannot be interrupted
except through that task cancellation. `services.supportsCancellation` and
`services.require(_:)` let you test for a service rather than assume it.

Keep-alives reach the host from `archive.extract`, `archive.pack`,
`viewer.render`, and the six long file-system methods (`fs.openRead`,
`fs.readChunk`, `fs.writeChunk`, `fs.commitWrite`, `fs.delete`,
`fs.rename`). A `ViewerPlugin` can keep implementing the 2-arg
`render(fileAt:options:)` (source-compatible with 3.0) or override
`render(fileAt:options:services:)` (added in 3.1) to report keep-alive
progress and stop on cancellation. The sample's `/slow.bin` (in
`Sources/SamplePluginMemoryFS`) shows keep-alive and cancel in use.

**File bytes are pulled, a chunk at a time (SDK 2).** A file-system plugin
answers `fs.openRead` / `fs.readChunk` (an empty chunk is end of file) and
`fs.openWrite` / `fs.writeChunk` / `fs.commitWrite` / `fs.abortWrite`. tc4mac
asks for the next chunk only when it has room, so memory stays bounded
whatever the file size. A written file must stay invisible under its name
until `fs.commitWrite` — stage it elsewhere and publish on commit — and
`fs.abortWrite` must leave no trace. SDK 2 replaced SDK 1's whole-file
`fs.read` / `fs.write`; tc4mac refuses plugins built against SDK 1.

## Upgrading

SDK 3 removes API that tc4mac never called and moves writing into separate
protocols. The wire is unchanged. See `CHANGELOG.md` for the migration
steps.

## Samples

- [tc4mac-sample-mht](https://github.com/lagueux/tc4mac-sample-mht) — packer: MHTML saved pages
- [tc4mac-sample-iphone](https://github.com/lagueux/tc4mac-sample-iphone) — file system: browse an iPhone
- [tc4mac-sample-markdown](https://github.com/lagueux/tc4mac-sample-markdown) — viewer: Markdown in Lister
- [tc4mac-sample-imageinfo](https://github.com/lagueux/tc4mac-sample-imageinfo) — content: image properties as columns

## Licence

MIT. See `LICENSE`.
