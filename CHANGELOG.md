# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## ayoprismatic/nimbus-parallel-flow 1.0.2

- Enabled strict Luau and optimization level 2. Added types for pools, futures, codecs, and worker messages.
- Enabled native compilation for numeric buffer loops and Vector3 packing. The wire format and public API are unchanged.
- Reused callbacks in shared maps and `mapInto` and removed temporary lookup tables from `Faces` decoding.
- Added regression checks for all 64 `Faces` masks, shared map errors, and chunk offsets.
- Updated the offline test harness to preserve compiler directives and let Lune exit after pool tests.
- Aligned the sequential and worker payload benchmarks so both run the same computation.

## ayoprismatic/nimbus-parallel-flow 1.0.1

- Reduced scalar encoding overhead for records and nested tables without changing the wire format or public API.

## ayoprismatic/nimbus-parallel-flow 1.0.0

Fork of Nimbus Parallel Flow V20 (upstream `main` at 542f0fb, MIT). The public API is the same.

The fixes come from two independent AI reviews and from the offline spec. Every fix has a test:
- `lune run test/spec` covers Serializer, TypeCodecs and PFTask: 47 checks. 9 of them failed on upstream.
- `lune run test/pool_spec` covers pools under a mock Roblox runtime: 22 checks. 11 of them failed on upstream.

The mock runs "parallel" code serially, so neither spec measures real Actor timing or thread safety. That is not
verified in Studio yet.

### Added

- `createPool` takes `container` and `runner`, so the Actors can live outside the library. This lets a server keep
  them in ServerScriptService and a client keep them under PlayerScripts.
- Each Actor gets a `PF_Library` ObjectValue, so its runner finds the library wherever the Actors live.
- `Engine/ClientRunner.client.luau`: the runner as a LocalScript, for client pools.
- `getStats().replaced`: how many timed-out workers were replaced.
- Variable-length codecs: `stride = 0` plus `size(value)`, with a `decode` that returns `(value, bytesRead)`.
- A Rojo project (`default.project.json`) and this Wally package.

### Changed

- **Default containers and runners now run.**
  - Clients get a LocalScript runner under PlayerScripts.
  - Servers get a Script runner in a `ParallelFlowWorkers` folder in ServerScriptService.
  - Upstream put both under the library, where Scripts don't run when the library sits in ReplicatedStorage. Clients
    also always got the server runner.
- **Built-in codecs have fixed ids, sorted by name.** Every VM agrees on them, whatever else it registered first.
  Upstream assigned ids in hash order, so registering a type before load could make a Vector2 decode as a BrickColor.
- **Other codecs travel with their type name.** They decode in any VM that registered them. A VM without the codec
  decodes the value as nil, warns, and keeps reading.
- **Workers encode their output before returning to the serial phase.** They retry in the serial phase only if a
  custom codec needs it.
- **Submit batches split evenly over the workers.** A frame's batches are `min(jobs, workers)` contiguous ranges whose
  sizes differ by at most one: 4 jobs on 3 workers run as 2+1+1, not 2+2.

### Fixed: pools

- A worker that times out might still be running its job, so it is never reused. A fresh Actor takes its slot, and
  late replies from the old one are ignored.
  - Before: the worker was lost for good.
  - Before: once all workers were lost, every later job hung, because waiting for a worker had no limit.
  - Now: waiting for a worker is bounded by `timeout`.
- Cancelling a `dispatch` while it was in flight released its worker twice (two jobs could then share one Actor) and
  never returned. Now each job owns its worker until it settles, and settles once.
- Every worker message gets exactly one reply. A module that fails to load, input that fails to decode and output
  that fails to encode now fail the job at once. Before, they failed silently until the timeout.
- `destroy()` now fails in-flight jobs and wakes everything waiting for a worker or a prewarm. Before, those futures
  never settled.
- Errors outside kernels (encoding, decoding, a throwing `onError`) can no longer skip settlement.
  - `FilterAsync`, `PipelineAsync` and `mapTablesAsync` reject their future instead of hanging.
  - `mapTablesAsync` keeps its errors.
- `submit(module, nil)` runs its kernel. Before, the worker counted jobs with `#args` and dropped trailing nils, while
  still reporting success.
- `dispatch` returns `false` when the kernel does. It used to return nil.
- Map and batch replies keep nil results in place, so a chunk with a nil result is no longer lost.
- Workers join the free list only after their handshake, which they send once every topic is bound. A worker whose
  runner never starts takes no jobs.
- `prewarm` waits for each worker to confirm the load. A failed load isn't remembered as warm.
- Calibration measures latency with a bare ping, and keeps the results of the elements it sampled.
  - A first adaptive `map` runs each element once. Upstream ran sampled elements up to three times.
  - The latency floor no longer includes kernel time.
- Jobs cancelled before their batch is sent are dropped.
- Batches update the round-trip statistics.
- `mapInto` sends each chunk only its own slice of a plain input. Upstream sent the whole input once per chunk.
- The nested-data SharedTable threshold applies on its own. It used to be gated by the flat-data threshold.

### Fixed: serializer and codecs

- Mixed tables keep every key. `{1, 2, label = "x"}` used to lose `label`, because any table with `#t > 0` was
  encoded as an array.
- Arrays longer than 8 that start with a number, Vector3 or CFrame use the packed layout only when every element has
  that type. Before, any other element made encode throw.
- A table that contains itself raises a clear error instead of overflowing the stack. Only tables nested more than 64
  deep are checked, so ordinary data pays nothing.
- `-0` keeps its sign.
- EnumItems decode to the same EnumItem. They used to decode to their Value number.
- `TypeCodecs.register` after load takes effect.
- `OnComplete` runs every callback, not only the last one. `Cancel` drops callbacks that can never run.
- DateTime keeps timestamps before 1970. It is now one f64 of milliseconds.
- Region3 declared 48 bytes but wrote 24, so 24 bytes of an earlier encode went out with it. It now encodes in 25
  bytes.
- RotationCurveKey:
  - decoded through an enum that doesn't exist;
  - transposed its rotation;
  - dropped its tangents.
- FloatCurveKey keeps its interpolation mode and tangents. It always came back Cubic.
- PathWaypoint keeps its Label.
- Pooled serializer states drop scratch buffers over 1 MiB, so one large encode doesn't pin its peak in every VM.

### Performance

- **Batches of buffers travel as they are**, in both directions, with no serializer.
  - `test/benches/batch_transport`: per round trip of three jobs, this removes 22/85/319 µs of main-thread work and
    10/80/272 µs of worker work, for 10/64/200 KB buffers.
  - The engine's own message copy remains.
- **Packed Vector3 and CFrame arrays no longer call a codec per element.** Encode+decode is 7% faster for 2k Vector3s
  and for 500 CFrames.
- **Cost of the fixes** (`test/benches/serializer`): small tables are up to 7% slower to encode, because each table's
  keys are now counted to tell arrays from maps.

### Open decisions (not changed)

- Workers still write the `PF_LastRunMs` attribute after every reply, and `PF_Busy` around every `dispatch`. Each
  write costs a serial-phase step. `getStats().lastRunMs` now comes from the replies, so these writes only matter to
  code that reads the attributes directly.
- A job that was already sent still runs after its future is cancelled. Skipping it would change kernel side effects.
