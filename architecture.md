# Neoagent architecture

See [Neoagent help](doc/neoagent.txt) for configuration and APIs and
[Applet help](doc/applet.txt) for the independent UI package.

```text
Composition
  ├── shared provider runtimes
  └── Agent
       ├── Profile, Workspace, and Session ──► storage
       ├── activity ──► Agent Loop
       │                 ├── Model ──► API adapter ──► HTTP transport
       │                 └── execute_tool policy ──► local or sandboxed Tool
       ├── retained processes ──► local or sandbox controller
       └── presentation ──► View ──► Renderer ──► Applet and Panes
```

## Core and execution

The core contains cancellable Runs, transports, API adapters, semantic messages,
file interfaces, and the Agent Loop. It does not depend on configuration,
Sessions, storage, Workspace policy, bundled Tools, Agents, or UI.

A Model exposes streaming inference and its capabilities. API adapters translate
semantic messages into provider protocols using explicit file readers and
copied request state. The shared HTTP client decodes JSON and SSE; the byte
transport owns network I/O and classifies transport failures. Callers own retry
policy and deadlines.

The Agent Loop receives its Model, messages, Tools, executor, steering, context,
and commit function as dependencies. The message owner commits authoritative
state before dependent work begins. Runs propagate cancellation through child
operations. Resource owners retain cleanup and diagnostics after an observer
cancels; completing a coroutine does not end native ownership.

## Agents and composition

Composition resolves a Profile's model constraints, prompt, tools, compaction
and presentation defaults against caller overrides and workspace preferences.
It owns provider runtimes, storage, trust and execution policy. Profiles
receive copied facts. Trust governs project instructions and skills; the
executor controls tool authority.

`setup()` adds a command-facing Applet that owns drafts, Agent selection, live
session claims and the Provider Shell. Each draft owns one accepted composition
and borrows shared configuration read-only. The Agent Applet must successfully
present a candidate before the draft accepts it. Rejected or stale changes
preserve selection and input. Submission, derivation and preference writes
use the accepted storage destination and selection scope.

An Agent owns a fixed Profile, workspace, Session and replaceable toolset.
Headless Agents use host effects and presentation helpers but defer the
view and renderer. Closing a view leaves the Agent alive.

The run lifecycle reserves the Agent before invoking callbacks. Further
submissions become steering. Session acceptance commits a claimed prompt;
failure or cancellation before acceptance restores the claim. Finalization
reconciles committed effects with missed events before releasing provider
use. Presentation observes copied, revisioned state and cannot undo a commit.

## Provider runtimes

Provider runtimes can serve several Agents. Agent, workspace and session
identity enter only at request shaping. ModelCatalog owns inventory and
validation, Authentication owns credentials and model wrapping, and provider
services own management operations. The Provider Shell owns panel refresh.

Service leases coordinate concurrent use and exclusive mutations, including
credential changes. Models acquire use before authentication. Remote file
preparation holds independent use; the workspace caches references while
sessions retain the bytes.

Credential storage is private and atomic. Provider state excludes credentials;
diagnostics identify the provider and exclude credentials and HTTP bodies.

## Sessions and persistence

A Session exposes messages and the active path through a conversation tree.
It is tool-free and can use memory or an injected store. Model context and
transcript segments are independent projections of the journal. The bundled
Store publishes one validated message projection shared by its Session facades.

Workspace storage owns Session documents, immutable attachment blobs, provider
mappings, and a rebuildable index. Attachments use content identity rather than
source paths. Same-workspace derivations share blobs; cross-workspace derivations
import attachments before publishing the destination. Persistence uncertainty
blocks further Store mutations.

The top-level composition owns Session derivation until it can publish an Agent.
Profile compatibility is checked there; Session and storage modules remain
independent of Profiles and UI. Model restoration commits against the active
Session path and current Agent selection.

## Request preparation and compaction

Chat and the Loop prepare one candidate from committed history. The Agent
discovers trusted resources per turn; its Profile supplies ephemeral context
shared by estimation, inference and compaction. That projection never enters
the journal or the Loop's working history. Models estimate the shaped request.
Preparation records the budget and rejects changed content. Only the final
candidate after steering is acknowledged.

Adapters tie transient protocol state to the turn's Run across tool calls,
retries, continuations and automatic compaction. Completion or cancellation
releases it. Routing tokens stay out of messages, request identity and storage.

Compaction components propose checkpoints. The Session validates the
projection, the model checks its budget and the Agent publishes against
unchanged source state. Reductions operate on copies. Native checkpoints
require their original model identity. Failed preparation blocks inference
and preserves committed history. Recovery is bounded and cancellable.

## Tools and sandbox placement

Tools own schemas, argument preparation, effects, message hooks, and
presentation. A prepared invocation holds copied arguments and execution input
separately from the Tool definition. Approval, local execution, and RPC consume
that same input. Tools retain their dependencies and do not select placement.
File arguments are resolved and authorized before effects; bundled file
replacement verifies regular-file identity.

A Toolset carries Tools, executor, process placement, execution facts, and
sandbox controls. Composition owns approval and placement; configuration may
decorate its executor. Replacing the Toolset changes new admissions, while
retained processes keep their authority. Profiles own prompt wording.

Restricted execution runs the recognized Tool implementation in a sandbox
worker. The worker receives copied execution input, never Agent, Session,
provider, Authentication, or UI state. Results cross as semantic values;
artifact bytes are verified and imported before publication. Verified filesystem
effects reach the parent independently of final result observation. Tool details
and executor metadata have separate owners.

Activation or policy failure blocks restricted execution without host fallback.
Explicitly granted parent Tools remain available. Bootstrap dependencies cannot
override filesystem denials. Parent supervision enforces deadlines even when a
worker is unresponsive.

Composition grants one search per validated invocation. The Loop bounds its
lifetime. Adapters identify the inference route for account and billing
checks. Credentials stay in the parent provider runtime.

RPC owns framing, ordering, bounded delivery, and request cancellation. Tool and
process domains define their own execution lifetimes. A `WorkerLease` owns
native execution and sandbox resources; an `Invocation` owns admission and one
final shutdown outcome. It retains the validated lease before startup and
finishes admission and cleanup independently of a cancelled caller. Closing or
observing the invocation yields the same outcome; native release is separate.
Diagnostic recipients survive until cleanup observation completes.

## Local subprocesses

The local subprocess API is independent of Tools, sandboxing, RPC, Agents, and
UI. Handles own execution and I/O; scopes bind handles to a caller's lifetime,
including resources allocated by failed startup. `run()` uses the same launch
machinery within a private scope. Tools retain output formatting and spill-file
policy.

Drivers own native creation, process identity, streams, signalling, and reaping.
Pipes and PTYs use Neovim/libuv and native FFI helpers without an extra
interpreter or supervisor process. WorkerLeases share pipe mechanics while
keeping their own protocol and shutdown policy.

Process outcome, bounded cleanup observation, and eventual native release are
independent facts. A failed cleanup deadline does not abandon resources or
prove release. Cancelling a waiter removes observation; disposing an owner
requests termination. Native owners remain responsible until release is
established.

POSIX supervision controls the original process group; descendants can escape
through job control or detachment. Windows uses Jobs. Full restricted
containment belongs to sandbox placement. The API reference specifies platform
requirements and limitations.

## Retained process sessions

`ProcessSessions` is Agent-owned, independent of activities, UI, the reusable
Loop, and durable Sessions. It owns process identities, capacity reservations,
controllers, and bounded output. Local controllers own subprocess scopes;
sandbox controllers own a worker for each target and retain their admitted
authority across sandbox toggles.

The publication owner reserves an admission before startup and commits the
handoff after durable Tool-result acceptance. Failed publication aborts
provisional work. Tools own delivery of process references and output; the
Loop supplies a generic acceptance boundary without depending on processes or
Agents. Cancelling a later poll preserves the target and unread output.

Target completion, controller cleanup, and native release are distinct. Remote
cleanup includes worker shutdown; capacity stays reserved until release is
proven, including failed starts and uncertain remote cleanup. Worker exit alone
is insufficient unless the native lease also proves descendant termination.
Forgetting a record cannot bypass this requirement. Output collection and
returned history have independent bounds so slow observers do not prevent
native draining.

## Windows sandbox authority

Windows isolation changes shared filesystem permissions, so authority outlives
individual invocations. One machine coordinator and journal admit compatible
policies and own provisioning and recovery. Configuration cannot create an
independent permission inventory over the same files. Native identities and
permission effects are recorded before allocation.

Each invocation has a private identity. The editor and sandbox host retain
independent custody of its authenticated Job. Authority retirement requires
proof that execution never began or that it has ended; a missing Job name or a
termination request is not evidence. Losing both owners leaves uncertain
authority quarantined until trustworthy recovery evidence is available.
Operational constraints and recovery instructions belong in
`:help neoagent-sandbox`.

## Presentation

Views consume copied semantic state; Renderers produce content Trees; Panes own
content and interaction; Applets own native surfaces, layout, and focus.
Publication is transactional and coordinated with native editing. Submitted
state and Trees are immutable borrowed values. The independent `applet` package
depends only on Neovim and its own modules. Image readers are explicit
capabilities, so presentation does not depend on Session or Workspace storage.

## HTTP recording

HTTP recording observes the byte transport without owning request results.
Recording failures cannot change provider outcomes. The recorder owns retention
and storage; Authentication classifies sensitive responses for redaction.
Ordinary bodies remain private user data, and sensitive response content never
enters temporary storage. Sharing precautions are in `:help neoagent-recording`.
