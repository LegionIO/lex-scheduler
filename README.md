# lex-scheduler

Schedule LegionIO tasks by interval, cron expression or absolute timestamp. `Actor::RunScheduler` polls due schedules, records each occurrence and task, and publishes through Legion Transport. The target consumer runs the work. A transformation routes the request through [lex-transformer](https://github.com/LegionIO/lex-transformer) first.

## Installation and upgrade

```bash
gem install lex-scheduler
```

Use Ruby 3.4+, legion-settings 1.4.5+, legion-data 1.11.0+ and legion-transport 1.4.32+. Connect Data and Transport, then run Legion’s normal Data and extension migrations. Scheduler and Task models must use the same database. The released Data and Transport APIs support this path without a Tasker outbox relay.

- Upgrading from 0.3 installs `007_schedule_occurrences` unchanged.
- Databases already at the main version of 007 keep their schedules, logs and occurrences.
- Migration 008 adds the missing columns and occurrence table on databases that ran the context-only version of 007.
- Migration 009 and the `ScheduleCollectorRecovery` model remain available for historical receipts. Scheduler 0.4.9 leaves all existing admissions, snapshots and `reply_mode` values unchanged.
- If you ran the development Tasker outbox, reconcile pending deliveries before switching publishers. Scheduler will not republish unresolved records automatically.

### Upgrading GitHub pollers to 0.4.9

Scheduler no longer scans for stalled GitHub polls, checks repository eligibility, reads saved replies or republishes original collector tasks. It ignores the old `extensions.scheduler.collector_recovery` setting. If your installation relies on automatic collector recovery, verify the GitHub workflow can reconcile the original operation before upgrading. A later poll cannot settle an uncertain send.

Ordinary schedules still dispatch to the registered source runner. For follow-up jobs, configure persisted chains and relationships. After eligible source completion, the framework sends a subtask check to Tasker, which selects the next job. The scheduling timer performs no relationship checks of its own.

## Schedule definitions

```ruby
Legion::Extensions::Scheduler::Data::Model::Schedule.create(
  name: 'reconcile', function_id: 42, interval: 300, active: true,
  payload: Legion::JSON.dump({ account_id: 123 }),
  context: Legion::JSON.dump({ principal_id: 'scheduler-service', principal_type: 'service',
                              correlation_id: 'reconcile-123', tenant_id: 'example' })
)
```

Set either a positive integer `interval` in seconds or a `cron` expression that Fugit recognizes as a cron pattern, duration or timestamp. A new interval starts at creation, a cron schedule waits for a matching boundary, and a timestamp runs once when due. API and MCP insertions may omit the name and use the Unix epoch for a schedule that has never run.

Use `payload` for a JSON object of business arguments. Legacy payloads wrapping `args` with optional `debug`, `function`, `function_id` or `runner_class` are unwrapped. Only the stored target determines the route. Set `context` separately for canonical metadata such as lineage, correlation, worker, tenant, debug and transformation options. The scheduler assigns the task and occurrence identity and rejects disabled or local-only targets.

When a schedule has `context.tenant_id`, Scheduler records that tenant on the task and sends the same value to the worker. A field inside the business payload cannot change the task tenant.

To bind a schedule to an existing chain, set `context` to a JSON object such as `{ "tenant_id": "example", "chain_id": 7 }`. Use the actual positive ID of the installed chain. Load the Data `Chain` model and verify the source registration, active chain, persisted relationships, completion handling and any configured transformation workers before activation. Scheduler never infers a chain from a function or converts existing schedules.

The original task stores the source `message_type` and `options` alongside the schedule, occurrence, definition version and chain IDs. Scheduler checks that the task is still queued and matches the saved schedule, arguments, tenant and registered route before publishing once. Scheduler creates no Tasker root or child.

**Keep schedules for named chains inactive** until you verify that Tasker can follow the persisted relationship after a scheduled source completes. Tasker 0.4.20 requires an `entry_binding` on the persisted parent task to select a named chain. Scheduler intentionally leaves that binding unset and rejects caller-supplied bindings.

Optional schedule fields include `transformation`, `task_ttl` in milliseconds and per-schedule `interval_basis`, `overlap_policy` and `misfire_policy`. Updating only `cron` replaces an interval and updating only `interval` replaces a cron. A cadence change increments `definition_version` unless the caller supplies it explicitly. A revised one-shot runs once under that new version. Deactivation stops new submissions while task outcomes continue to be reconciled.

## Reconcile an owned schedule

Use `Client#reconcile_schedule` for a complete definition replacement with revision checking. Supply `schedule_id: nil` and `expected_revision: nil` only to create a name that is absent in that scope. Calls preview by default; `dry_run: false` applies and `activate: true` explicitly enables the schedule.

```ruby
client = Legion::Extensions::Scheduler::Client.new
preview = client.reconcile_schedule(
  schedule_id: nil, expected_revision: nil,
  definition: { name: 'owned-poll', function_id: 42, interval: 60, payload: { account_id: 123 }, context: { tenant_id: 'example' } }
)
created = client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: preview[:definition], dry_run: false)
client.reconcile_schedule(schedule_id: created[:schedule_id], expected_revision: created[:current_revision],
                          definition: preview[:definition].merge(interval: 120), dry_run: false)
```

Only `name`, `function_id`, `cron`, `interval`, `payload`, `context`, `transformation`, `task_ttl`, `interval_basis`, `overlap_policy` and `misfire_policy` belong in the definition. Payload and context accept objects or their existing JSON representation. Stored transformations are strings. Omitted optional fields become empty objects or `nil`; supply the complete desired definition on every call. Target registration, clock and policies are validated for previews and applications. Reconciliation publishes no task.

Existing rows keep their tenant, principal, worker and chain/relationship scope, creation time, cursor and all occurrence/log references. Scope changes, duplicate names in the same scope and stale revisions return `{ success: false, changed: false, reason: :revision_conflict }`. Invalid input raises `InvalidSchedule`. A definition change increments `definition_version` and `lock_version`; activation alone increments `lock_version`. Exact replays increment neither. Apply returns the saved `current_revision` for the next request. Other writers that change a saved definition during reconciliation cause a conflict even if they did not increment its lock version.

The host registers this operation with `remote_invocable: false` and `mcp_exposed: false` through its canonical definitions DSL. The standalone Client retains its existing host-free loading path and directly exposes the same operation. Existing dispatch, framework controls and configured schedules retain their behavior.

## Settings

The following defaults live under `extensions.scheduler`.

| Setting | Default | Behavior |
|---|---|---|
| `poll_interval_seconds` | `1` | Interval between actor polls |
| `interval_basis` | `scheduled` | Use a fixed cadence or set `completed` to wait one interval from the last task outcome |
| `overlap_policy` | `forbid` | Wait for unfinished work or set `allow` for overlapping slots. Individual recurring pollers can select `allow_one_stale` |
| `stale_queue_after_seconds` | `300` | Minimum age of a broker-confirmed queue receipt before `allow_one_stale` permits a fresh slot |
| `misfire_policy` | `coalesce` | Select the latest missed slot, use `catch_up` for oldest first or use `skip` for slots beyond the grace period |
| `misfire_grace_seconds` | `60` | Maximum lateness accepted by `skip` |
| `max_catch_up` | `100` | Maximum slots considered per catch-up poll |
| `execution.max_depth` | `100` | Maximum descendant depth when reconciling transformed tasks |
| `schedule_queue.single_active_consumer` | `true` | Existing `scheduler.schedule` queue declaration |
| `schedule_queue.message_ttl_ms` | `5000` | Message lifetime on that queue and on refresh publications |

Queue arguments must match any existing broker declaration. The `lex.scheduler` exchange routes `schedule` and `lex.scheduler.runners.schedule.#` to the existing queue. `push_refresh` sends a legacy refresh and `refresh` remains a no-op. Only the singleton scheduling timer polls automatically.

## Delivery and completion

Use `allow_one_stale` only on an idempotent poller that marks active work
and checks the saved occurrence ID before starting a late delivery. Select
it on the individual schedule with a fixed interval, scheduled timing,
coalescing and no transformation. Scheduler writes the policy into the
stored task envelope and preserves the function's existing arguments.

After the grace period Scheduler can submit the latest distinct slot while
one matching, broker-confirmed task remains untouched in `task.queued`.
The original task keeps its ID and remains unresolved until its actual
outcome arrives. A running or updated task, an unconfirmed send, or two
outstanding deliveries stop further overlap. Check the destination worker
and broker before intervening. Ordinary `forbid` schedules continue to wait.

When the original worker reports a terminal outcome, Scheduler checks the
poll's task, tenant and saved occurrence before recording it. A poll that
predates opt-in can still finish. An occurrence from a different schedule
definition, a changed route or a claimed task cannot authorize overlap.
With two open deliveries, waiting longer or restarting the timer does not
create another slot. Scheduler never resends the older task or infers its
outcome from a later poll.

`schedule_tasks` returns `{ success:, recorded:, skipped:, errors: }`. The collector-only `recovery_publications` and `recovery_unknown` counters are gone in 0.4.9. A malformed schedule or failed delivery is logged with its original exception and schedule ID. Other schedules can still run. Programming errors propagate.

The scheduler commits the task and a unique occurrence before publishing, so competing polls cannot submit the same slot. On accepted publication it advances `last_run` to the logical slot and writes a `dispatched` log with `success: nil`. An explicit misfire skip advances the cursor without creating a task.

For a chain-bound source, a definite refusal retains the failed or blocked task and occurrence, records the reason and advances the matching definition's cursor past that slot. Only a distinct due slot can start new work. An unbound schedule keeps its legacy retry behavior after definite rejection. An interrupted publication leaves the slot reserved in either case. For bound sources, `schedule.unknown` means publication was reserved and its receipt is still uncertain. Reconcile the original task without resending it.

The next poll checks persisted task status and writes a separate outcome log. A terminal task can resolve an interrupted publication without inventing a delivery timestamp. Late confirmations preserve the outcome and never rewind the cursor. A completed interval waits for all transformed children and uses the observed completion time when the task has no terminal timestamp. An unknown outcome remains unresolved.

For `confirm_timeout`, the error log and the poll's `errors` entry include
`schedule_id`, `occurrence_id` and `task_id`. Use these IDs to check the
original task. A worker may already have received the message. If that task
later reports `task.skipped`, Scheduler records that outcome and advances the
cursor without adding a `dispatched` log or filling in `delivered_at`. A
timeout alone never releases a slot or requests another delivery.

For a multiplied task, Scheduler waits until all children have terminal outcomes. A failure takes precedence over cancellation, then a skip. Only a fully completed group records success. Check the outcome log’s `status` to distinguish `task.skipped`, `task.cancelled` and `task.failed`.

## Standalone client

Initialize Data and Transport, run migrations and load the target and scheduler models before dispatching work.

```ruby
require 'legion/extensions/scheduler/client'

client = Legion::Extensions::Scheduler::Client.new
client.schedule_tasks
client.send_task(function_id: 42, args: { account_id: 123 }, idempotency_key: 'request-123')
```

`send_task` publishes synchronously and returns `{ success:, created:, task:, status: }`. The optional idempotency key reuses a task for the same function while its row exists. Omitting it creates a new task. Legacy top-level business keywords and task metadata are also accepted. Supplying chain, schedule, occurrence, definition version or entry binding metadata returns `{ success: false, status: 'task.blocked', reason: :scheduled_origin_required }` without creating or publishing a task. Use the configured schedule for those roots. `data_model:` selects a scheduler model namespace and `fugit:` selects a parser.

## Operating modes

These inherited cache-based interfaces remain for compatibility while installed registrations, schedules, relationships and external callers are inventoried. Ordinary scheduling and `Client#schedule_tasks`, `Client#send_task` and `Client#reconcile_schedule` do not use operating modes. Tick owns its separate mode-transition operation; Scheduler does not forward requests to it.

With a connected cache, use `ModeScheduler#evaluate_mode`, `ModeTransition#transition(mode:, force: false)` or `EmergencyPromotion#promote(event_type:)`. Mode transitions protect critical tasks unless forced.

Transition and promotion accept both string and symbol keywords. A missing mode or event type returns `nil` without accessing the cache. Unsupported modes still raise an argument error.

The defaults for `modes` and `mode_schedule` use local time. Active runs from 08–17, idle from 18–21, dream from 22–05 and maintenance from 06–07. The first matching configured mode wins. Both `default_mode` and `emergency_mode` default to `active`. The default `emergency_patterns` are `extinction` and `consent_violation`. The default `mode_cache_ttl_seconds` is 3600.

## Development

The Gemfile uses local Settings, Data and Transport gems when their sibling checkouts exist. CI resolves released gems. Tests use disposable SQLite databases and in-process Transport.

## License

MIT
