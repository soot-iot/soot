# Soot design documents

Each document opens with a status line saying what is implemented and
what is planned. Where a document and a library's own README or
moduledocs disagree about an exact name or option, the library is
right.

To try the whole thing, start with
[A first device, end to end](FIRST-DEVICE.md): a backend on your own
machine and one device, on a Nerves board or on the same machine.

| Document | Covers | Status |
|---|---|---|
| [SPEC.md](SPEC.md) | Backend v0.1: principles, topology, the backend libraries, device-side architecture | Implemented |
| [DEVICE-SPEC.md](DEVICE-SPEC.md) | Device libraries: `soot_device_protocol`, `soot_device`; telemetry stored in Mobius and uploaded as Arrow batches | Implemented, except a `soot_device_nerves` shim (planned) |
| [POLICY-SPEC.md](POLICY-SPEC.md) | Authorization: Device / System / User actors, default policies, no-bypass lint | Implemented in the backend libraries; shared `soot_credo` and admin role policies planned |
| [UI-SPEC.md](UI-SPEC.md) | Installer composition, generated project shape, admin UI | Mostly implemented; exceptions listed at its top |
| [GENERATOR-SPEC.md](GENERATOR-SPEC.md) | File-by-file manifest of what each installer generates | Implemented |
| [INTEGRATION-SPEC.md](INTEGRATION-SPEC.md) | The end-to-end integration test (`scripts/integration_e2e.sh`) | Implemented, except a booted device |
| [SCALING.md](SCALING.md) | Single-node ceilings and how to lift each one | Guidance; numbers are envelopes, not benchmarks |
| [SPEC-2.md](SPEC-2.md) | Backend roadmap after v0.1: hardening, operations features, scale-out | Mostly planned |
| [WORKFLOW-SPEC.md](WORKFLOW-SPEC.md) | Workflow engine (`soot_workflows`) | Planned; nothing built |
