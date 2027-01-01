# Changelog

## [0.4.10] - 2027-01-01

### Fixed
- Require a committed occurrence for chain-bound source publication. Direct `send_task` requests for scheduled origin return `task.blocked` with `scheduled_origin_required` before task creation.
- Save the registered source envelope and recheck the original task, schedule, tenant and active chain before sending. Keep rejected slots and their failure receipts. An interrupted confirmation stays unresolved against the same task.

## [0.4.9] - 2026-12-31

### Changed
- Scheduler no longer scans for stalled GitHub polls, looks up saved replies or republishes original collector tasks. The `collector_recovery` setting and the optional `recovery_publications` and `recovery_unknown` counters are retired.
- Migration 009 and historical admissions remain intact. Generic scheduling still reserves uncertain deliveries, permits one fresh slot with `allow_one_stale` and reconciles terminal task outcomes after restart.

## [0.4.8] - 2026-12-31

### Added
- Native Client regression coverage for previewing and reversing an inactive schedule's captured canonical definition with expected revisions. Verify retained IDs, scope, cursor and uncertain task/occurrence/log history, no dispatch and no revision churn on replay. The scheduling implementation is unchanged.

## [0.4.7] - 2026-12-30

### Added
- Preview and reconcile complete schedule definitions through the Schedule runner and standalone Client. Require an expected revision or explicit expected absence, preserve scope, IDs, cursor and history, and never publish from reconciliation.
- Create schedules inactive by default and change activation without revising their definition. Exact replays retain both revision counters.

## [0.4.6] - 2026-12-28

### Added
- Recover stalled read-only GitHub collector polls through one durable publication admission per original task and occurrence. Require the existing schedule opt-in, tracked repository and unchanged native execution scope; preserve original receipts and uncertain delivery outcomes.
- Add migration 009 for recovery admissions and report confirmed recovery publications separately from unknown sends. Duplicate ticks and interrupted startup cannot spend another publication attempt.

## [0.4.5] - 2026-12-24

### Fixed
- Identify a timed-out publisher confirmation by schedule, occurrence and task in the error log and poll result. Keep delivery unknown until the original task reports an outcome, including a skip.

## [0.4.4] - 2026-12-24

### Fixed
- Reconcile late poll outcomes against the original task, tenant and occurrence. A changed task link cannot apply another task's outcome.
- Recheck the saved route, schedule definition and execution scope before allowing one stale queued poll to overlap. Preserve older unmarked deliveries and keep both outstanding polls blocked until a genuine outcome arrives.

## [0.4.3] - 2026-12-24

### Added
- Let an explicitly opted-in, coalescing poller advance to a fresh interval after one confirmed, untouched queued delivery stalls. Preserve the original task and occurrence. Running work, missing broker confirmation and a second unresolved delivery still block overlap.

### Fixed
- Preserve the elapsed time of a queue receipt when an explicit clock has an offset and SQLite stores local timestamps without a time zone.

## [0.4.2] - 2026-12-24

### Fixed
- Preserve the scheduled tenant on the stored task so Tasker can verify the same scope on a completion. This applies to direct and transformed jobs.

## [0.4.1] - 2026-12-23

### Fixed
- Dispatch scheduled tasks through released Data models and Transport messages. Tasker’s unreleased execution outbox is no longer required.
- Restore the `scheduler.schedule` queue declaration, its single active consumer and 5,000 ms message lifetime. Bind both the legacy refresh route and the generated runner routes.
- Restore `push_refresh`, `refresh`, unkeyed `send_task`, wrapped schedule arguments and top-level submission keywords. Explicit idempotency keys still deduplicate direct submissions.
- Accept both string and symbol keywords for mode transitions and emergency promotions. Missing modes and event types retain the 0.3 no-op behavior.
- Keep skipped and cancelled children distinct from failures in schedule outcomes. A real failure still takes precedence over both.
- Honor registered runner routing keys. Reject disabled and local-only targets before recording or publishing work.
- Accept the existing API and MCP insert shape with no name and a Unix epoch cursor. An absolute timestamp runs once, and catch-up starts at creation.
- Handle interval-to-cron edits and revised one-shot timestamps from API and MCP clients. A cadence change advances the definition version without clearing previous occurrences.
- Preserve migration 007 and existing schedules, occurrence records and logs. Migration 008 completes the schema only on databases with the development variant of 007.
- Resume scheduling after an interrupted publisher when the persisted task proves completion. A late confirmation preserves the outcome and cannot rewind the cursor.

### Changed
- Require a connected Transport for publication. Keep task creation and occurrence reservation together, publish after commit, and advance the cursor on confirmed dispatch or an explicit skip.
- Release rejected slots for a later poll. Hold ambiguous confirmations for reconciliation to avoid duplicate delivery.
- Keep overlap, completion and bounded catch-up policies. Reconcile terminal status through the Task model, including transformed children.
- Test against published dependencies in CI. Standalone client loading no longer opens a task model before database setup.

## [0.4.0] - 2026-10-30

### Added
- Atomic schedule occurrence claims with durable task/outbox creation in migration 007.
- Configurable interval basis, overlap and bounded misfire policies; completion tracking reads persisted task outcomes, including transformed fanout.
- Canonical metadata in a separate schedule `context` field, preserving business payloads without allowing target overrides.
- Real SQLite/task-substrate integration coverage for races, invalid definitions, rollback, recovery and completion.

### Changed
- `last_run` records the logical occurrence cursor, not broker delivery or runner completion.
- Scheduler dispatch is exclusively via the lex-tasker durable outbox relay; direct submissions require `idempotency_key:`.
- Standalone parser injection now controls schedule parsing; all runners use settings/logging/cache helpers and return Hashes.
- Require legion-settings 1.4.5, legion-data 1.11.0 with migration 144, legion-transport 1.4.32, and lex-tasker 0.4.0.
- Keep ancestry bounds in Scheduler-local settings; use immutable Transport task-protocol and Scheduler occurrence identities so local settings cannot reinterpret durable outcomes.
- Read live extension settings through framework-injected helpers; standalone clients use the standard settings helper and boot-time default registration.

### Removed
- Obsolete no-op refresh actor/message/queue and custom SendTask message; canonical task envelopes serve both direct and transform routes.
- Mock framework/spec scaffolding and tests that only restated implementation defaults.

## [0.3.4] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.3.3] - 2026-03-22

### Changed
- Add legion-cache, legion-crypt, legion-data, legion-json, legion-logging, legion-settings, legion-transport as runtime dependencies
- Replace direct `Legion::JSON.load` call in `Runners::Schedule#schedule_tasks` with `json_load` helper
- Update spec_helper with real sub-gem helper requires and `Helpers::Lex` stub
- Update spec stubs to use specific constant guards (`defined?(Legion::Data::Model::*)`) instead of broad `defined?(Legion::Data)` guards

## [0.3.2] - 2026-03-22

### Fixed
- `schedule_tasks` query uses `active: true` instead of `active: 1` for PostgreSQL boolean compatibility

### Changed
- `RunScheduler` actor now uses `Singleton` mixin for leader election instead of soft cache lock
- `refresh` runner is now a no-op (leadership enforcement moved to actor level)
- `schedule_tasks` no longer checks `scheduler_schedule_lock` cache key (leadership enforced by Singleton mixin)

## [0.3.0] - 2026-03-18

### Fixed
- Migrations 001/002 rewritten as Sequel DSL (cross-DB: SQLite, PostgreSQL, MySQL)
- Migration 005 column type `File` -> `String, text: true`
- ScheduleLog model class name (was defining duplicate `Schedule`)
- Queue TTL from 5ms to 5000ms (messages were expiring instantly)
- Nil guard on `last_run` (was TypeError on new schedules)
- Nil guard on function lookup (was NoMethodError on missing function)
- Removed dead cron guard (`Time.now < previous_time` was always false)
- ScheduleLog records now created after each dispatch
- Entry point `data_required?` is now class method only (framework requirement)

### Added
- Standalone `Scheduler::Client` for programmatic schedule management
- Comprehensive spec coverage (92%+)

### Removed
- ModeScheduler, ModeTransition, EmergencyPromotion runners (dead code, no actor wiring)
- Dead `message_example` in Refresh message (copy-paste from lex-node)

## [0.2.0] - 2026-03-17

### Added
- `Runners::ModeScheduler`: time-based operating mode evaluation (active/idle/dream/maintenance)
- `Runners::ModeTransition`: orchestrated mode transitions with critical task blocking and force override
- `Runners::EmergencyPromotion`: immediate active mode promotion on critical events (extinction, consent violation)
- Configurable schedules, emergency patterns, and transition settings

### Fixed
- Emergency promotion logging uses safe method dispatch for private `Legion::Logging.warn`

## [0.1.4] - 2026-03-13

### Added
- Initial release
