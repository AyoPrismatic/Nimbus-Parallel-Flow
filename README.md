> **AI-improved fork.** This is `ayoprismatic/nimbus-parallel-flow`, a fork of
> [Nimbus Parallel Flow](https://github.com/definitelynotnnova/Nimbus-Parallel-Flow) by definitelynotnnova (@nnoveil).
> Changes were made with AI assistance (Claude and Codex). This fork is not affiliated with or endorsed by the upstream author.
> Run `lune run test/spec` and `lune run test/pool_spec` from the repository root to check the package offline.
> To install version `1.0.2` or a compatible update, add this dependency to `wally.toml`.
>
> ```toml
> ParallelFlow = "ayoprismatic/nimbus-parallel-flow@^1.0.2"
> ```
>
> Same API as upstream V20. Every fix, with its test, is in [CHANGELOG.md](CHANGELOG.md). Worth knowing when coming
> from upstream:
> - `createPool()` defaults can now run anywhere: a LocalScript runner under `PlayerScripts` on clients, and a Script
>   runner in a `ServerScriptService` folder on servers. `container` and `runner` still override them.
> - A worker that times out is replaced by a fresh Actor; `getStats()` counts these in `replaced`.
> - Custom codecs: register them in every VM that sends or receives the type (in a worker module too). Variable-length
>   codecs use `stride = 0`, `size(value)`, and a `decode` that returns `(value, bytesRead)`.
> - Pool behavior is tested with Lune mocks and offline REngine checks. Real Actor timing still needs a Studio check.

# Parallel-Flow
Nimbus Parallel Flow - Parallel processing library

A parallel processing library for Roblox. It distributes work across worker Actors, runs it in parallel, and returns the results in order. The actor messaging, binary serialization, and thread synchronization are handled internally.

@nnoveil
Nimbus Systems
