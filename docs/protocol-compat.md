# Protocol compatibility

zharness serves the DeepSeek Harness `/api` RPC surface natively in Zig
(`src/server/apiproxy/`). This page is the compatibility contract: which methods
the vendored web UI (0.1.6-alpha.1) can rely on, which are conditional, and
which are intentionally absent.

**Source of truth:** `src/server/apiproxy/protocol_manifest.zig`. A test compares
that manifest with the literals `router.zig` dispatches, so this table cannot
drift silently:

```bash
zig build test -Dtest-filter="protocol manifest"
```

## Transport

- Unary calls: `POST /api/<method>` with a JSON body.
- Server push: WebSocket `/api/events.mux` (session events) and
  `/api/events.host` (workspace/session liveness).
- Approvals and questions: `POST /api/respond`; `$events.result` settles a
  pending approval/answer.
- Legacy minimal JSON API on the same port: `POST /run`, `GET /sessions`,
  `GET /healthz`, `GET /events`.
- Unknown methods return the upstream bad-request envelope, so a panel for a
  method we do not implement idles instead of breaking the page.

## Methods

| Method | Status | Notes |
|---|---|---|
| `$events.result` | implemented | approval answer channel |
| `agentPreset.list` | implemented |  |
| `agentPreset.select` | implemented |  |
| `agentPresets.list` | implemented |  |
| `agentPresets.select` | implemented |  |
| `commands.list` | implemented |  |
| `credentials.describe` | partial | requires a credentials store |
| `credentials.set` | partial | requires a credentials store |
| `credentials.unset` | partial | requires a credentials store |
| `directoryPicker.createDirectory` | implemented |  |
| `directoryPicker.list` | implemented |  |
| `dynamic.getClientCode` | implemented |  |
| `dynamic.invoke` | implemented |  |
| `dynamicCordisRunner.inventory` | implemented |  |
| `dynamicCordisRunner.syncInspectManifest` | implemented |  |
| `host.describe` | implemented |  |
| `host.openPath` | partial | requires the openPath callback |
| `llm.discoverModels` | partial | static profile catalog; no endpoint probe |
| `llm.listConfigurableProviders` | implemented |  |
| `llm.listProviders` | implemented |  |
| `llm.providers` | implemented |  |
| `permissionPresets.catalog` | implemented |  |
| `pluginInventory.list` | partial | requires the plugin inventory dep |
| `pluginInventory/list` | partial | slash alias of pluginInventory.list |
| `session.cancel` | implemented |  |
| `session.create` | implemented |  |
| `session.fork` | implemented |  |
| `session.history` | implemented |  |
| `session.list` | implemented |  |
| `session.modelCatalog` | implemented |  |
| `session.models` | implemented |  |
| `session.page` | implemented |  |
| `session.prompt` | implemented |  |
| `session.rename` | implemented |  |
| `session.search` | partial | requires the searchSessions dep (serve wires it) |
| `session.selectModel` | implemented |  |
| `session/fork` | implemented | slash alias of session.fork |
| `settings.canOpenAgentPresetDirectory` | partial | requires a settings store |
| `settings.describe` | partial | requires a settings store |
| `settings.mutate` | partial | requires a settings store |
| `settings.openDocument` | partial | requires a settings store and openPath |
| `settings.replace` | partial | requires a settings store |
| `settings.update` | partial | requires a settings store |
| `skill.list` | implemented |  |
| `skills.list` | implemented | alias of skill.list |
| `subagent.history` | implemented |  |
| `subagent.list` | implemented |  |
| `subagents.history` | implemented | alias of subagent.history |
| `subagents.list` | implemented | alias of subagent.list |
| `workspace.archiveSession` | implemented |  |
| `workspace.create` | implemented |  |
| `workspace.delete` | implemented |  |
| `workspace.insertBefore` | implemented |  |
| `workspace.insertSessionBefore` | implemented | alias of workspace.insertBefore |
| `workspace.list` | implemented |  |
| `workspace.rename` | implemented |  |
| `zharness.jobs.list` | implemented | zharness extension |
| `zharness.trajectory.get` | implemented | zharness extension |
| `zharness.workflowRun.get` | implemented | zharness extension |
| `zharness.workflowRun.list` | implemented | zharness extension |

`goal.*` is dispatched by prefix as one namespace (`goal.list`, `goal.get`,
`goal.create`, `goal.update`, `goal.delete`).

## Intentionally absent

| Method | Why |
|---|---|
| `host.listDirectory` | one synthesized workspace; no directory browsing |
| `host.createDirectory` | same |

## Known deviations from upstream

- `session.fork` copies the full transcript; `atSeq` anchoring is ignored.
- `session.search` ranks by total match count (upstream ranks by the strongest
  matching message) and excludes tool results from the searchable surface.
- Settings, credentials and plugin inventory return the upstream error envelope
  unless the host wired the matching store.
- No auth and no TLS: the server binds loopback only.
