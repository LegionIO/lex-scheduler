# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Scheduler::Runners::Schedule do
  subject(:client) { Legion::Extensions::Scheduler::Client.new }

  let(:now) { Time.utc(2026, 10, 30, 12) }
  let(:function_id) do
    extension_id = Legion::Data::Model::Extension.insert(name: 'example', namespace: 'Legion::Extensions::Example', exchange: 'example')
    runner_id = Legion::Data::Model::Runner.insert(extension_id: extension_id, name: 'jobs', namespace: 'Legion::Extensions::Example::Runners::Jobs')
    Legion::Data::Model::Function.insert(runner_id: runner_id, name: 'perform')
  end
  let(:deliveries) { [] }
  let(:chain_id) { Legion::Data::Model::Chain.insert(name: 'example') }
  let(:queue) { Legion::Transport::Connection.channel.queue_declare_without_recording_topology('scheduler-spec') }

  before do
    queue.bind('example', routing_key: 'example.jobs.perform')
    queue.bind('task', routing_key: 'task.subtask.transform')
    queue.subscribe(manual_ack: false) { |info, properties, payload| deliveries << [info, properties, Legion::JSON.load(payload)] }
  end

  def create_schedule(**values)
    Legion::Extensions::Scheduler::Data::Model::Schedule.insert({ name: 'recurring', function_id: function_id, interval: 60, created: now,
                                         payload: Legion::JSON.dump({ value: 7 }) }.merge(values))
  end

  describe '#reconcile_schedule' do
    let(:definition) do
      { name: 'owned', function_id: function_id, interval: 60, task_ttl: 0,
        payload: { value: false, count: 0, items: [], label: '' }, context: { tenant_id: 'example', debug: false } }
    end

    it 'previews, creates inactive and exactly replays without publishing or churning revisions' do
      preview = client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition)
      expect(preview).to include(success: true, changed: true, dry_run: true, schedule_id: nil, current_revision: nil, proposed_revision: 0)
      expect(preview[:definition]).to include(payload: definition[:payload], context: definition[:context], task_ttl: 0)
      expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(0)
      created = client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition, dry_run: false)
      expect(created).to include(success: true, changed: true, active: false, current_revision: 0, definition_version: 1)
      id = created.fetch(:schedule_id)
      expect(client.reconcile_schedule(schedule_id: id, expected_revision: 0, definition: definition)).to include(changed: false, proposed_revision: 0)
      expect(client.reconcile_schedule(schedule_id: id, expected_revision: 0, definition: preview[:definition], dry_run: false))
        .to include(changed: false, current_revision: 0, definition_version: 1)
      expect(client.reconcile_schedule(schedule_id: id, expected_revision: 0, definition: definition, activate: true, dry_run: false))
        .to include(changed: true, current_revision: 1, definition_version: 1, active: true)
      expect(Legion::Data::Model::Task.count).to eq(0)
      expect(deliveries).to be_empty
    end

    it 'revises and reverses a captured definition in place while retaining uncertain work and refusing conflicts' do
      id = create_schedule(name: 'owned', active: false, last_run: now - 60, context: Legion::JSON.dump(definition[:context]))
      schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[id]
      captured = schedule.values.slice(*%i[name function_id cron interval payload context transformation task_ttl interval_basis overlap_policy misfire_policy])
      preview = client.reconcile_schedule(schedule_id: id, definition: captured, expected_revision: 0)
      expect(preview).to include(success: true, changed: false, dry_run: true, schedule_id: id, current_revision: 0, proposed_revision: 0)
      captured = preview.fetch(:definition)
      task = Legion::Data::Model::Task.create(function_id: function_id, tenant_id: 'example', status: 'task.queued', function_args: '{}', payload: '{}')
      occurrence = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
        schedule_id: id, task_id: task.id, occurrence_key: "schedule:#{id}:1:original",
        scheduled_at: now - 60, recorded_at: now - 60, status: 'schedule.recorded'
      )
      log = Legion::Extensions::Scheduler::Data::Model::ScheduleLog.create(schedule_id: id, function_id: function_id, status: 'dispatched')
      history = [occurrence.values.dup, log.values.dup, task.values.dup]
      definition[:interval] = 120
      expect(client.reconcile_schedule(schedule_id: id, definition: definition, expected_revision: 0, dry_run: false))
        .to include(success: true, changed: true, schedule_id: id, current_revision: 1, definition_version: 2, active: false)
      expect(schedule.refresh.values).to include(interval: 120, last_run: now - 60, created: now)
      expect([occurrence.refresh.values, log.refresh.values, task.refresh.values]).to eq(history)
      saved = schedule.values.dup
      expect(client.reconcile_schedule(schedule_id: id, definition: definition, expected_revision: 0, dry_run: false))
        .to eq(success: false, changed: false, reason: :revision_conflict)
      expect(client.reconcile_schedule(schedule_id: id, definition: definition.merge(context: { tenant_id: 'other' }), expected_revision: 1, dry_run: false))
        .to include(success: false, reason: :revision_conflict)
      expect(schedule.refresh.values).to eq(saved)
      expect(client.reconcile_schedule(schedule_id: id, definition: captured, expected_revision: 1, dry_run: false))
        .to include(success: true, changed: true, schedule_id: id, current_revision: 2, definition_version: 3, active: false)
      expect(schedule.refresh.values).to include(interval: 60, last_run: now - 60, created: now)
      expect(client.reconcile_schedule(schedule_id: id, definition: captured, expected_revision: 2, dry_run: false))
        .to include(success: true, changed: false, current_revision: 2, definition_version: 3, active: false)
      expect([occurrence.refresh.values, log.refresh.values, task.refresh.values]).to eq(history)
      expect(deliveries).to be_empty
    end

    it 'holds expected absence and rejects an ambiguous name within the same scope' do
      id = create_schedule(name: 'owned', context: Legion::JSON.dump(definition[:context]))
      expect(client.reconcile_schedule(schedule_id: nil, definition: definition, expected_revision: nil, dry_run: false))
        .to include(success: false, reason: :revision_conflict)
      create_schedule(name: 'owned', context: Legion::JSON.dump(definition[:context]))
      expect(client.reconcile_schedule(schedule_id: id, definition: definition, expected_revision: 0))
        .to include(success: false, reason: :revision_conflict)
      expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(2)
    end

    it 'keeps independent tenant names distinct while treating missing and nil scope as the same absence' do
      create_schedule(name: 'owned', context: Legion::JSON.dump(definition[:context]))
      expect(client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition.merge(context: { tenant_id: 'other' }), dry_run: false))
        .to include(success: true)
      create_schedule(name: 'unscoped')
      expect(client.reconcile_schedule(schedule_id: nil, expected_revision: nil,
                                       definition: definition.merge(name: 'unscoped', context: { tenant_id: nil }), dry_run: false))
        .to include(success: false, reason: :revision_conflict)
    end

    it 'detects a legacy definition write that did not advance lock_version before applying' do
      id = create_schedule(name: 'owned', context: Legion::JSON.dump(definition[:context]))
      allow(client).to receive(:schedule_apply_definition).and_wrap_original do |apply, **arguments|
        Legion::Extensions::Scheduler::Data::Model::Schedule[id].update(payload: Legion::JSON.dump({ value: 'other writer' }))
        apply.call(**arguments)
      end
      expect(client.reconcile_schedule(schedule_id: id, expected_revision: 0, definition: definition, dry_run: false))
        .to include(success: false, reason: :revision_conflict)
      schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[id]
      expect(Legion::JSON.load(schedule[:payload])).to eq(value: 'other writer')
      expect(schedule[:lock_version]).to eq(0)
    end

    it 'serializes competing expected-absence creations without a second schedule' do
      function_id
      ready = Queue.new
      start = Queue.new
      workers = Array.new(2) do
        Thread.new do
          ready << true
          start.pop
          Legion::Extensions::Scheduler::Client.new.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition, dry_run: false)
        end
      end
      2.times { ready.pop }
      2.times { start << true }
      results = workers.map(&:value)
      expect(results.count { |result| result[:success] }).to eq(1)
      expect(results.count { |result| result[:reason] == :revision_conflict }).to eq(1)
      expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(1)
    end

    it 'rejects invalid definitions and control inputs before mutation, including disabled registered targets' do
      [{ id: 9 }, { last_run: now }, { lock_version: 9 }, { active: true }, { definition_version: 9 }, { interval: 0 },
       { cron: '* * * * *' }, { overlap_policy: 'other' }, { payload: false }].each do |extra|
        expect { client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition.merge(extra), dry_run: false) }
          .to raise_error(Legion::Extensions::Scheduler::InvalidSchedule)
      end
      expect { client.reconcile_schedule(schedule_id: nil, expected_revision: 0, definition: definition) }
        .to raise_error(Legion::Extensions::Scheduler::InvalidSchedule)
      expect { client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition, activate: 'true') }
        .to raise_error(Legion::Extensions::Scheduler::InvalidSchedule)
      Legion::Data::Model::Function[function_id].update(active: false)
      expect { client.reconcile_schedule(schedule_id: nil, expected_revision: nil, definition: definition, activate: true, dry_run: false) }
        .to raise_error(Legion::Extensions::Scheduler::InvalidSchedule, /disabled/)
      expect(Legion::Extensions::Scheduler::Data::Model::Schedule.count).to eq(0)
      expect(deliveries).to be_empty
    end
  end

  it 'publishes an interval once per due slot and logs dispatch without claiming task completion' do
    schedule_id = create_schedule(overlap_policy: 'allow')
    expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 1)
    expect(client.schedule_tasks(now: now + 59)[:recorded]).to eq(0)
    expect(client.schedule_tasks(now: now + 60)[:recorded]).to eq(1)
    expect(deliveries.size).to eq(2)
    expect(Legion::Data::Model::Task.count).to eq(2)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(schedule_id: schedule_id).map(&:values)).to all(include(success: nil,
                                                                                                                                 status:  'dispatched'))
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now + 60)
  end

  it 'allows one newer coalesced poll after the enabled grace period and keeps the old receipt unresolved' do
    id = create_schedule
    expect(client.schedule_tasks(now: now)).to include(recorded: 1)
    original = Legion::Data::Model::Task.first
    snapshot = original.values.dup
    expect(client.schedule_tasks(now: now + 900)).to include(recorded: 0)

    Legion::Extensions::Scheduler::Data::Model::Schedule[id].update(overlap_policy: 'allow_one_stale')
    Legion::Settings.with_overlay(extensions: { scheduler: { stale_queue_after_seconds: 600 } }) do
      expect(client.schedule_tasks(now: now + 599)).to include(recorded: 0)
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 1)
    end
    expect(client.schedule_tasks(now: now + 3600)).to include(recorded: 0)
    expect(original.refresh.values).to eq(snapshot)
    slots = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id).all
    expect(slots.map(&:scheduled_at)).to eq([now, now + 600])
    expect(slots.map(&:completed_at)).to eq([nil, nil])
    expect(deliveries.map { |delivery| delivery.last[:task_id] }).to eq(slots.map(&:task_id))
    expect(deliveries.last.last).not_to have_key(:overlap_policy)
    expect(Legion::JSON.load(slots.last.task[:payload])).to include(overlap_policy: 'allow_one_stale')
    slots.last.task.update(status: 'task.completed')
    expect(client.schedule_tasks(now: now + 3660)).to include(recorded: 1)
    expect(slots.first.refresh.completed_at).to be_nil
    original.update(status: 'task.skipped')
    expect(client.schedule_tasks(now: now + 3661)).to include(recorded: 0)
    expect(slots.first.refresh.status).to eq('task.skipped')
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(task_id: original.id).order(:id).select_map(:status))
      .to eq(%w[dispatched task.skipped])
  end

  it 'leaves old GitHub polls and their recovery admissions untouched across repeated ticks' do
    # The historical destination is just persisted routing data. No collector code is loaded.
    target = Legion::Data::Model::Function[function_id]
    target.update(name: 'collect')
    target.runner.update(routing_key: 'github.technical_events')
    target.runner.extension.update(exchange: 'github')
    queue.bind('github', routing_key: 'github.technical_events.collect')
    id = create_schedule(name: 'github/collect', overlap_policy: 'allow_one_stale', payload: Legion::JSON.dump({ repository: 'example/project' }))
    expect(client.schedule_tasks(now: now)).to eq(success: true, recorded: 1, skipped: 0, errors: [])
    expect(client.schedule_tasks(now: now + 300)).to eq(success: true, recorded: 1, skipped: 0, errors: [])
    expect(client.schedule_tasks(now: now + 900)).to eq(success: true, recorded: 0, skipped: 0, errors: [])

    slots = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id).all
    recoveries = Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery
    expect(slots.map(&:scheduled_at)).to eq([now, now + 300])
    expect(recoveries.count).to eq(0)
    slots.zip(%w[admitted publishing]).each do |slot, status|
      recoveries.create(task_id: slot.task_id, schedule_id: id, occurrence_id: slot.id, envelope: slot.task.payload,
                        original_task: Legion::JSON.dump(slot.task.values.slice(:id, :function_id, :function_args, :tenant_id, :status)),
                        original_occurrence: Legion::JSON.dump({ slot_id: slot.id, slot_schedule_id: id, slot_occurrence_key: slot.occurrence_key }),
                        admitted_at: now + 900, status: status, reply_mode: 'republish', publication_started_at: status == 'publishing' ? now + 901 : nil)
    end
    admissions = recoveries.order(:id).map(&:values)
    originals = slots.map { |slot| [slot.values.dup, slot.task.values.dup] }

    restarted = Legion::Extensions::Scheduler::Client.new
    [1800, 3600].each do |elapsed|
      expect(restarted.schedule_tasks(now: now + elapsed)).to eq(success: true, recorded: 0, skipped: 0, errors: [])
    end
    expect(recoveries.order(:id).map(&:values)).to eq(admissions)
    expect(slots.map { |slot| [slot.refresh.values, slot.task.refresh.values] }).to eq(originals)
    expect(deliveries.map { |delivery| delivery.last[:task_id] }).to eq(slots.map(&:task_id))
    expect(Gem.loaded_specs).not_to have_key('lex-github')
    expect(Legion::Extensions.const_defined?(:Github, false)).to be(false)
  end

  it 'records the same instant for an offset clock on SQLite without a configured database zone' do
    previous = Sequel.database_timezone
    application = Sequel.application_timezone
    Sequel.database_timezone = nil
    Sequel.application_timezone = nil
    create_schedule(overlap_policy: 'allow_one_stale', created: now.getlocal)
    offset = Time.now.utc_offset == 32_400 ? '-08:00' : '+09:00'
    expect(client.schedule_tasks(now: now.getlocal(offset))).to include(recorded: 1)
    slot = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first
    expect(slot.delivered_at.to_time).to eq(now)
    expect(client.schedule_tasks(now: (now + 300).getlocal(offset))).to include(recorded: 1)
  ensure
    Sequel.database_timezone = previous
    Sequel.application_timezone = application
  end

  context 'when a delivery from before stale overlap returns late' do
    let(:slots) { Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id) }
    let(:schedule) { Legion::Extensions::Scheduler::Data::Model::Schedule[slots.first.schedule_id] }
    let(:original) { slots.first }
    let(:other) { slots.last }

    before do
      create_schedule(context: Legion::JSON.dump({ tenant_id: 'example' }))
      expect(client.schedule_tasks(now: now)).to include(recorded: 1)
      schedule.update(overlap_policy: 'allow_one_stale')
      expect(client.schedule_tasks(now: now + 300)).to include(recorded: 1)
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
    end

    it 'reconciles the original skip once and admits only one later slot' do
      survivor = other.task.values.dup
      identity = original.values.slice(:id, :task_id, :occurrence_key)
      original.task.update(status: 'task.skipped')

      expect(client.schedule_tasks(now: now + 600)).to include(success: true, recorded: 1)
      expect(Legion::Extensions::Scheduler::Client.new.schedule_tasks(now: now + 1200)).to include(success: true, recorded: 0)
      expect(original.refresh.values).to include(**identity, status: 'task.skipped')
      expect(other.task.refresh.values).to eq(survivor)
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(task_id: original.task_id).order(:id).select_map(:status))
        .to eq(%w[dispatched task.skipped])
      expect(deliveries.map { |delivery| delivery.last[:task_id] }).to eq(slots.select_map(:task_id))
    end

    it 'does not accept a terminal status from another tenant or occurrence' do
      task = original.task
      packet = Legion::JSON.load(task.payload)
      task.update(status: 'task.skipped', tenant_id: 'other')
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
      task.update(tenant_id: 'example', payload: Legion::JSON.dump(packet.merge(occurrence_id: other.id)))
      expect(client.schedule_tasks(now: now + 660)).to include(recorded: 0)
      expect(original.refresh.completed_at).to be_nil
      expect(deliveries.size).to eq(2)
    end

    it 'waits when the terminal task acquired different lineage or the slot time no longer matches its key' do
      original.task.update(status: 'task.skipped', parent_id: other.task_id)
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
      original.task.update(parent_id: nil)
      original.update(scheduled_at: now + 1)
      expect(client.schedule_tasks(now: now + 660)).to include(recorded: 0)
      expect(original.refresh.completed_at).to be_nil
    end

    it 'honors original outcomes after a cadence change without borrowing the old definition for new overlap' do
      original.task.update(status: 'task.skipped')
      schedule.update(interval: 90)
      expect(client.schedule_tasks(now: now + 600)).to include(success: true, recorded: 0)
      expect(original.refresh.status).to eq('task.skipped')
      expect(other.refresh.completed_at).to be_nil
      other.task.update(status: 'task.completed')
      expect(client.schedule_tasks(now: now + 690)).to include(success: true, recorded: 1)
      expect(other.refresh.status).to eq('task.completed')
      expect(deliveries.last.last).to include(definition_version: 2, tenant_id: 'example')
    end

    it 'does not settle a terminal task using a claim read before its tenant changed' do
      original.task.update(status: 'task.skipped')
      allow(client).to receive(:schedule_task_outcome).and_wrap_original do |read, **options|
        read.call(**options).tap do |result|
          original.task.update(tenant_id: 'other') if result
        end
      end
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
      expect(original.refresh.completed_at).to be_nil
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.count).to eq(2)
    end

    it 'does not write a terminal outcome onto an occurrence rebound during reconciliation' do
      original.task.update(status: 'task.skipped')
      allow(client).to receive(:schedule_task_outcome).and_wrap_original do |read, **options|
        read.call(**options).tap do |result|
          original.update(task_id: other.task_id) if result
        end
      end
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
      expect(original.refresh.completed_at).to be_nil
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.count).to eq(2)
    end

    it 'keeps a claimed, redirected or mismatched survivor from authorizing another poll' do
      original.task.update(status: 'task.skipped')
      task = other.task
      packet = Legion::JSON.load(task.payload)
      changes = [{ master_id: original.task_id }, { idempotency_key: 'reserved' },
                 { payload: Legion::JSON.dump(packet.merge(definition_version: 99)) },
                 { payload: Legion::JSON.dump(packet.merge(runner_class: 'Other')) }]
      changes.each do |fields|
        saved = task.values.slice(*fields.keys)
        task.update(fields)
        expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
        task.update(saved)
      end
      other.update(occurrence_key: "schedule:999:1:#{now.iso8601(6)}")
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
      expect(deliveries.size).to eq(2)
    end

    it 'rechecks changes to the schedule context before admitting a fresh slot' do
      original.task.update(status: 'task.skipped')
      allow(client).to receive(:schedule_claim).and_wrap_original do |claim, **options|
        schedule.update(context: Legion::JSON.dump({ tenant_id: 'other' }))
        claim.call(**options)
      end
      expect(client.schedule_tasks(now: now + 600)).to include(recorded: 0)
      expect(deliveries.size).to eq(2)
    end
  end

  it 'keeps the stale allowance disabled for a running, claimed or changed task' do
    create_schedule(overlap_policy: 'allow_one_stale')
    expect(client.schedule_tasks(now: now)).to include(recorded: 1)
    task = Legion::Data::Model::Task.first
    changes = [{ status: 'task.running' }, { tenant_id: 'other' }, { updated: now }, { function_args: '{}' },
               { payload: '{}' }, { results: '{}' }, { cancelled_at: now }]
    changes.each do |fields|
      original = task.values.slice(*fields.keys)
      task.update(fields)
      expect(client.schedule_tasks(now: now + 3600)).to include(success: true, recorded: 0)
      task.update(original)
    end
    expect(deliveries.one?).to be(true)
  end

  it 'preserves an unconfirmed reservation even when stale overlap is enabled' do
    create_schedule(overlap_policy: 'allow_one_stale')
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :confirm_timeout, accepted: false)
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(client.schedule_tasks(now: now + 86_400)).to include(success: true, recorded: 0)
    expect(Legion::Transport::Publisher).to have_received(:publish).once
  end

  it 'rechecks a delayed consumer that starts between the stale check and the next slot claim' do
    create_schedule(overlap_policy: 'allow_one_stale')
    expect(client.schedule_tasks(now: now)).to include(recorded: 1)
    task = Legion::Data::Model::Task.first
    allow(client).to receive(:schedule_claim).and_wrap_original do |original, **fields|
      task.update(status: 'task.running')
      original.call(**fields)
    end
    expect(client.schedule_tasks(now: now + 600)).to include(success: true, recorded: 0)
    expect(deliveries.size).to eq(1)
    expect(task.refresh.status).to eq('task.running')
  end

  it 'requires an explicit direct scheduled interval and a positive stale threshold' do
    id = create_schedule(overlap_policy: 'allow_one_stale')
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[id]
    Legion::Settings.with_overlay(extensions: { scheduler: { stale_queue_after_seconds: 0 } }) do
      expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    end
    [{ interval_basis: 'completed' }, { misfire_policy: 'catch_up' }, { transformation: '$.result' }].each do |fields|
      original = schedule.values.slice(*fields.keys)
      schedule.update(fields)
      expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
      schedule.update(original)
    end
    schedule.update(overlap_policy: nil)
    Legion::Settings.with_overlay(extensions: { scheduler: { overlap_policy: 'allow_one_stale' } }) do
      expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    end
    expect(deliveries).to be_empty
  end

  it 'fails on an invalid cron without advancing the cursor or creating a task' do
    schedule_id = create_schedule(interval: nil, cron: 'not a cron')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to be_nil
    expect(Legion::Data::Model::Task.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'rejects conflicting interval and cron definitions' do
    create_schedule(cron: '* * * * *')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(Legion::Data::Model::Task.count).to eq(0)
  end

  it 'does not repeat the cron boundary when polling at the exact same instant' do
    schedule_id = create_schedule(interval: nil, cron: '* * * * *', created: now - 60)
    expect(client.schedule_tasks(now: now)[:recorded]).to eq(1)
    expect(client.schedule_tasks(now: now)[:recorded]).to eq(0)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now)
    expect(deliveries.size).to eq(1)
  end

  it 'waits for a one-shot timestamp and does not dispatch it again' do
    create_schedule(interval: nil, cron: '2026-10-30 12:01:00 UTC')
    expect(client.schedule_tasks(now: now)[:recorded]).to eq(0)
    expect(client.schedule_tasks(now: now + 60)[:recorded]).to eq(1)
    expect(client.schedule_tasks(now: now + 3600)[:recorded]).to eq(0)
    expect(deliveries.size).to eq(1)
  end

  it 'does not repeat a completed legacy one-shot with only a cursor and no occurrence row' do
    create_schedule(interval: nil, cron: '2026-10-30 12:00:00 UTC', last_run: now)
    expect(client.schedule_tasks(now: now + 3600)).to include(success: true, recorded: 0)
    expect(deliveries).to be_empty
  end

  it 'does not rewind the cursor when a revised one-shot is already overdue' do
    id = create_schedule(interval: nil, cron: '2026-10-30 12:00:00 UTC')
    expect(client.schedule_tasks(now: now)[:recorded]).to eq(1)
    Legion::Data::Model::Task.first.update(status: 'task.completed')
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[id]
    schedule.update(cron: '2026-10-30 11:59:00 UTC')
    expect(client.schedule_tasks(now: now + 1)[:recorded]).to eq(1)
    Legion::Data::Model::Task.last.update(status: 'task.completed')
    expect(client.schedule_tasks(now: now + 2)[:recorded]).to eq(0)
    expect(schedule.refresh[:last_run]).to eq(now)
  end

  it 'runs a changed one-shot once per definition while preserving prior occurrences' do
    id = create_schedule(interval: nil, cron: '2026-10-30 12:00:00 UTC')
    expect(client.schedule_tasks(now: now)[:recorded]).to eq(1)
    Legion::Data::Model::Task.first.update(status: 'task.completed')
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[id]
    change = { cron: '2026-10-30 12:01:00 UTC' }
    schedule.update(change)
    expect(schedule[:definition_version]).to eq(2)
    expect(client.schedule_tasks(now: now + 59)[:recorded]).to eq(0)
    expect(client.schedule_tasks(now: now + 60)[:recorded]).to eq(1)
    Legion::Data::Model::Task.last.update(status: 'task.completed')
    schedule.refresh.update(change)
    expect(schedule[:definition_version]).to eq(2)
    expect(client.schedule_tasks(now: now + 61)[:recorded]).to eq(0)
    expect(deliveries.map { |_, _, payload| payload[:definition_version] }).to eq([1, 2])
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count).to eq(2)
  end

  it 'replaces a single cadence field for API and MCP partial updates' do
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[create_schedule]
    schedule.update(cron: '*/5 * * * *')
    expect(schedule.refresh.values).to include(interval: nil, cron: '*/5 * * * *', definition_version: 2)
    schedule.update(interval: 120)
    expect(schedule.refresh.values).to include(interval: 120, cron: nil, definition_version: 3)
    schedule.update(active: false)
    expect(schedule.refresh[:definition_version]).to eq(3)
  end

  it 'keeps explicit version numbers and reports conflicting definitions' do
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[create_schedule]
    schedule.update(interval: 120, cron: '*/5 * * * *', definition_version: 8)
    expect(schedule.refresh[:definition_version]).to eq(8)
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(deliveries).to be_empty
  end

  it 'does not dispatch an inactive schedule' do
    create_schedule(active: false)
    expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 0)
    expect(Legion::Data::Model::Task.count).to eq(0)
  end

  [nil, '{"value": <%= value %>}'].each do |transformation|
    it "keeps business input separate from authoritative target for #{transformation ? 'transform' : 'direct'} dispatch" do
      payload = { function_id: 999, function: 'hijack', runner_class: 'Bad', task_id: 999, principal_id: 'admin', tenant_id: 'ignored', value: 7 }
      context = { function_id: 999, function: 'hijack', runner_class: 'Bad', task_id: 999,
                  principal_id: 'service-id', principal_type: 'service', tenant_id: 'example', correlation_id: 'trace',
                  engine: 'erb', schema: { type: 'object' }, engine_options: { strict: true }, depth: 2 }
      create_schedule(payload: Legion::JSON.dump(payload), context: Legion::JSON.dump(context), transformation: transformation)
      expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 1)
      info, properties, options = deliveries.fetch(0)
      expect(options).to include(function_id: function_id, function: 'perform', args: payload, principal_id: 'service-id',
                                 runner_class: 'Legion::Extensions::Example::Runners::Jobs', correlation_id: 'trace',
                                 engine: 'erb', schema: { type: 'object' }, engine_options: { strict: true }, depth: 2)
      expect(options[:task_id]).to eq(Legion::Data::Model::Task.first[:id])
      expect(properties.headers[:task_id]).to eq(options[:task_id])
      expect(options[:tenant_id]).to eq('example')
      expect(Legion::Data::Model::Task.first[:tenant_id]).to eq(options[:tenant_id])
      expect(info.routing_key).to eq(transformation ? 'task.subtask.transform' : 'example.jobs.perform')
      expect(Legion::Data::Model::Task.first[:status]).to eq(transformation ? 'transformer.queued' : 'task.queued')
      expect(Legion::JSON.load(Legion::Data::Model::Task.first[:function_args])).to eq(payload)
    end
  end

  it 'reports rejected publication without a dispatch log or advancing the schedule' do
    schedule_id = create_schedule
    queue.unbind('example', routing_key: 'example.jobs.perform')
    result = client.schedule_tasks(now: now)
    expect(result).to include(success: false, recorded: 0)
    expect(result[:errors]).to contain_exactly(include(schedule_id: schedule_id))
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to be_nil
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.count).to eq(0)
    expect(Legion::Data::Model::Task.count).to eq(1)
    expect(deliveries).to be_empty
  end

  it 'continues processing valid schedules after another definition fails' do
    create_schedule(interval: nil, cron: 'not a cron')
    create_schedule(name: 'valid')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 1)
    expect(deliveries.size).to eq(1)
  end

  it 'coalesces missed intervals to the latest slot' do
    schedule_id = create_schedule(created: now - 600)
    expect(client.schedule_tasks(now: now)[:recorded]).to eq(1)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now)
  end

  it 'bounds catch-up and preserves remaining slots for later polls' do
    schedule_id = create_schedule(created: now - 180, misfire_policy: 'catch_up', overlap_policy: 'allow')
    Legion::Settings.with_overlay(extensions: { scheduler: { max_catch_up: 2 } }) do
      expect(client.schedule_tasks(now: now)[:recorded]).to eq(2)
      expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now - 120)
      expect(client.schedule_tasks(now: now)[:recorded]).to eq(2)
    end
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now)
    expect(deliveries.size).to eq(4)
  end

  it 'advances an old skipped cron slot without creating a task' do
    schedule_id = create_schedule(interval: nil, cron: '0 * * * *', created: now - 7200, misfire_policy: 'skip')
    expect(client.schedule_tasks(now: now + 120)).to include(recorded: 0, skipped: 1)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now)
    expect(Legion::Data::Model::Task.count).to eq(0)
    expect(client.schedule_tasks(now: now + 121)).to include(recorded: 0, skipped: 0)
  end

  it 'rejects unsupported misfire policies instead of falling through to dispatch' do
    create_schedule(misfire_policy: 'replace')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(Legion::Data::Model::Task.count).to eq(0)
  end

  it 'accepts the API and MCP insert shape, including epoch and no explicit name' do
    id = Legion::Extensions::Scheduler::Data::Model::Schedule.insert(
      function_id: function_id, last_run: Time.at(0), cron: '2026-10-30 12:01:00 UTC', active: true, payload: '{}'
    )
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id][:name]).to eq("Function #{function_id}")
    expect(client.schedule_tasks(now: now)).to include(recorded: 0)
    expect(client.schedule_tasks(now: now + 60)).to include(recorded: 1)
    expect(client.schedule_tasks(now: now + 120)).to include(recorded: 0)
    expect(deliveries.size).to eq(1)
  end

  it 'starts catch-up at creation instead of replaying decades from the epoch' do
    create_schedule(last_run: Time.at(0), misfire_policy: 'catch_up', overlap_policy: 'allow')
    expect(client.schedule_tasks(now: now + 60)).to include(recorded: 2)
    expect(deliveries.size).to eq(2)
  end

  it 'accepts wrapped 0.3 schedule payloads without nesting args or overriding the target' do
    create_schedule(payload: Legion::JSON.dump({ args: { query: 'sample' }, debug: true, runner_class: 'Other' }))
    expect(client.schedule_tasks(now: now)).to include(recorded: 1)
    expect(deliveries.first.last).to include(args: { query: 'sample' }, debug: true, runner_class: 'Legion::Extensions::Example::Runners::Jobs')
  end

  it 'delivers a registered source once with its persisted chain and occurrence identity' do
    runner = Legion::Data::Model::Function[function_id].runner
    runner.update(routing_key: 'lex.example.runners.jobs')
    runner.extension.update(exchange: 'lex.example')
    queue.bind('lex.example', routing_key: 'lex.example.runners.jobs.#')
    id = create_schedule(context: Legion::JSON.dump({ chain_id: chain_id, tenant_id: 'example' }))
    expect(client.schedule_tasks(now: now)).to eq(success: true, recorded: 1, skipped: 0, errors: [])
    expect(Legion::Extensions::Scheduler::Client.new.schedule_tasks(now: now)).to eq(success: true, recorded: 0, skipped: 0, errors: [])
    slot = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first
    expect(deliveries.size).to eq(1)
    expect(deliveries.first.first.routing_key).to eq('lex.example.runners.jobs.perform')
    expect(deliveries.first.last).to include(runner_routing_key: 'lex.example.runners.jobs.perform', function_id: function_id, function: 'perform',
                                             args: { value: 7 }, chain_id: chain_id, schedule_id: id, occurrence_id: slot.id, task_id: slot.task_id)
    saved = Legion::JSON.load(slot.task.payload)
    expect(saved).to include(chain_id: chain_id, occurrence_id: slot.id, message_type: 'dynamic')
    expect(saved).not_to have_key(:entry_binding)
    expect(saved[:options]).to include(schedule_id: id, occurrence_id: slot.id, definition_version: 1, chain_id: chain_id,
                                       tenant_id: 'example', args: { value: 7 }, routing_key: 'lex.example.runners.jobs.perform')
    slot.task.update(status: 'task.completed')
    expect(client.schedule_tasks(now: now + 1)).to include(success: true, recorded: 0)
    expect(slot.refresh.status).to eq('task.completed')
  end

  context 'with a configured source chain' do
    let(:scope) { { chain_id: chain_id, tenant_id: 'example' } }
    let(:slots) { Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence }

    it 'refuses direct and keyed attempts to supply scheduled origin without creating a task' do
      [{ context: scope }, { 'chain_id' => chain_id }, { context: { 'entry_binding' => scope } },
       { schedule_id: 1, occurrence_id: 2, idempotency_key: 'caller' }].each do |request|
        expect(client.send_task(function_id: function_id, **request)).to eq(success: false, status: 'task.blocked', reason: :scheduled_origin_required)
      end
      expect(Legion::Data::Model::Task.count).to eq(0)
      expect(slots.count).to eq(0)
      expect(deliveries).to be_empty
    end

    it 'preserves transformation input separately from routing and native scope' do
      args = { tenant_id: 'other', chain_id: 99, task_id: 22, function_id: 33 }
      create_schedule(context: Legion::JSON.dump(scope), payload: Legion::JSON.dump(args), transformation: '$.value')
      expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 1)
      expect(deliveries.first.first.routing_key).to eq('task.subtask.transform')
      expect(deliveries.first.last).to include(**scope, task_id: slots.first.task_id, function_id: function_id, args: args)
      expect(Legion::JSON.load(slots.first.task.payload)).to include(message_type: 'transform', options: include(transformation: '$.value', args: args))
    end

    it 'retains the failed slot and error identity after an unroutable publication' do
      id = create_schedule(context: Legion::JSON.dump(scope))
      queue.unbind('example', routing_key: 'example.jobs.perform')
      result = client.schedule_tasks(now: now)
      slot = slots.first
      expect(result[:errors]).to contain_exactly(include(schedule_id: id, occurrence_id: slot.id, task_id: slot.task_id, error: /unroutable/))
      expect(slot.task.status).to eq('task.failed')
      expect(slot.values).to include(status: 'task.failed', delivered_at: nil, occurrence_key: "schedule:#{id}:1:#{now.iso8601(6)}")
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.first.values).to include(task_id: slot.task_id, success: false, status: 'unroutable')
      queue.bind('example', routing_key: 'example.jobs.perform')
      expect(Legion::Extensions::Scheduler::Client.new.schedule_tasks(now: now)).to include(recorded: 0)
      expect(slots.select_map(:task_id)).to eq([slot.task_id])
      expect(deliveries).to be_empty
    end

    it 'holds confirmation uncertainty across duplicate publication attempts, polls and client restart' do
      create_schedule(context: Legion::JSON.dump(scope))
      allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :confirm_timeout, accepted: false)
      expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
      slot = slots.first
      expect(slot.values).to include(status: 'schedule.unknown', completed_at: nil, delivered_at: nil)
      expect(slot.task.status).to eq('task.queued')
      restarted = Legion::Extensions::Scheduler::Client.new
      expect(restarted.send(:schedule_publish, task: slot.task, occurrence: slot, options: Legion::JSON.load(slot.task.payload)[:options]))
        .to include(accepted: false)
      expect(restarted.schedule_tasks(now: now + 60)).to include(recorded: 0)
      expect(Legion::Transport::Publisher).to have_received(:publish).once
      slot.task.update(status: 'task.skipped')
      expect(restarted.schedule_tasks(now: now + 5)).to include(recorded: 0)
      expect(slot.refresh.values).to include(status: 'task.skipped', delivered_at: nil)
    end

    it 'records a blocked root on an inactive chain without retrying it on activation' do
      id = create_schedule(context: Legion::JSON.dump(scope))
      chain = Legion::Data::Model::Chain[chain_id]
      chain.update(active: false)
      result = client.schedule_tasks(now: now)
      slot = slots.first
      expect(result[:errors]).to contain_exactly(include(schedule_id: id, occurrence_id: slot.id, task_id: slot.task_id))
      expect(slot.task.status).to eq('task.blocked')
      chain.update(active: true)
      expect(client.schedule_tasks(now: now)).to include(recorded: 0)
      expect(deliveries).to be_empty
    end

    it 'keeps pre-send failure distinct from lost confirmation and permits the next distinct slot' do
      create_schedule(context: Legion::JSON.dump(scope))
      allow(Legion::Transport::Messages::Dynamic).to receive(:new).and_raise(Legion::Transport::PayloadTooLarge, 'oversize')
      expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
      failed = slots.first
      expect(failed.task.status).to eq('task.failed')
      expect(failed.delivered_at).to be_nil
      allow(Legion::Transport::Messages::Dynamic).to receive(:new).and_call_original
      expect(client.schedule_tasks(now: now + 60)).to include(success: true, recorded: 1)
      expect(slots.count).to eq(2)
      expect(deliveries.size).to eq(1)
      expect(deliveries.first.last[:task_id]).not_to eq(failed.task_id)
    end

    it 'rejects conflicting root metadata without falling back to an unbound schedule' do
      [{ function_id: function_id + 1 }, { occurrence_id: 8 }, { entry_binding: {} }, { chain_id: 'bad' }].each do |conflict|
        create_schedule(context: Legion::JSON.dump(scope.merge(conflict)))
      end
      expect(client.schedule_tasks(now: now)[:errors].size).to eq(4)
      expect(slots.count).to eq(0)
      expect(deliveries).to be_empty
    end

    it 'rechecks the exact committed source, schedule and active chain before sending' do
      id = create_schedule(context: Legion::JSON.dump(scope))
      schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[id]
      claim = client.send(:schedule_claim, schedule: schedule.values, scheduled_at: now, now: now, skip: false)
      task = claim[:task]
      expect(client.send(:schedule_publish, **claim, options: claim[:options].merge(tenant_id: 'other'))).to include(accepted: false)
      [[schedule, { active: false }], [schedule, { definition_version: 2 }], [Legion::Data::Model::Chain[chain_id], { active: false }],
       [task, { tenant_id: 'other' }], [task, { status: 'task.running' }], [task, { cancelled_at: now }], [task, { payload: '{}' }],
       [claim[:occurrence], { task_id: nil }]].each do |row, changes|
        original = row.values.slice(*changes.keys)
        row.class.where(id: row.id).update(changes)
        expect(client.send(:schedule_publish, **claim)).to include(accepted: false)
        row.class.where(id: row.id).update(original)
      end
      expect(deliveries).to be_empty
      expect(client.send(:schedule_publish, **claim)).to include(accepted: true)
      expect(client.send(:schedule_publish, **claim)).to include(accepted: false)
      expect(deliveries.size).to eq(1)
    end
  end

  it 'uses a custom legacy exchange and queue when the runner has no registered prefix' do
    runner = Legion::Data::Model::Function[function_id].runner
    runner.update(queue: 'other')
    runner.extension.update(exchange: 'custom')
    queue.bind('custom', routing_key: 'custom.other.perform')
    create_schedule
    expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 1)
    expect(deliveries.first.first.routing_key).to eq('custom.other.perform')
  end

  it 'rejects disabled and local-only targets before creating tasks or advancing a schedule' do
    create_schedule
    function = Legion::Data::Model::Function[function_id]
    function.update(remote_invocable: false)
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    function.update(remote_invocable: true)
    function.runner.update(active: false)
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count).to eq(0)
    expect(Legion::Data::Model::Task.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'records one occurrence and one publication when two schedulers race' do
    create_schedule
    gate = Queue.new
    pollers = Array.new(2) do
      Thread.new do
        gate.pop
        Legion::Extensions::Scheduler::Client.new.schedule_tasks(now: now)
      end
    end
    2.times { gate << true }
    results = pollers.map(&:value)
    expect(results).to all(include(success: true))
    expect(results.sum { |result| result[:recorded] }).to eq(1)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count).to eq(1)
    expect(Legion::Data::Model::Task.count).to eq(1)
    expect(deliveries.size).to eq(1)
  end

  it 'publishes a previously unroutable slot when its destination becomes available' do
    create_schedule
    queue.unbind('example', routing_key: 'example.jobs.perform')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(Legion::Data::Model::Task.first[:status]).to eq('task.failed')
    queue.bind('example', routing_key: 'example.jobs.perform')
    expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 1)
    expect(deliveries.size).to eq(1)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first[:delivered_at]).to eq(now)
  end

  it 'keeps a slot reserved when the broker confirmation is lost' do
    create_schedule
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :confirm_timeout, accepted: false)
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(client.schedule_tasks(now: now + 60)).to include(recorded: 0)
    expect(Legion::Transport::Publisher).to have_received(:publish).once
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first[:delivered_at]).to be_nil
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.count).to eq(0)
  end

  it 'identifies a confirmation timeout and advances only after the delivered poll reports a skip' do
    scope = Legion::JSON.dump({ tenant_id: 'example', correlation_id: 'private-reference' })
    id = create_schedule(interval: 120, overlap_policy: 'allow_one_stale', context: scope)
    logs = Legion::Extensions::Scheduler::Data::Model::ScheduleLog
    slots = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence
    allow(client).to receive(:handle_exception).and_call_original
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **options|
      receipt = publish.call(**options)
      next receipt unless deliveries.one?

      receipt.merge(status: :confirm_timeout, accepted: false, error: 'private-detail')
    end

    result = client.schedule_tasks(now: now + 28)
    packet = deliveries.first.last
    slot = slots.first
    ids = { schedule_id: id, occurrence_id: slot.id, task_id: slot.task_id }
    message = "confirm_timeout delivery=unknown schedule_id=#{id} occurrence_id=#{slot.id} task_id=#{slot.task_id}"
    expect(packet).to include(**ids, tenant_id: 'example')
    expect(result).to include(success: false, recorded: 0, errors: [ids.merge(error: message)])
    expect(client).to have_received(:handle_exception).with(have_attributes(message: message), level: :error, operation: :schedule_tasks, **ids).once
    expect(slot.values).to include(status: 'schedule.recorded', delivered_at: nil, completed_at: nil)
    expect(logs.count).to eq(0)
    expect(client.schedule_tasks(now: now + 32)).to include(recorded: 0)

    Legion::Data::Model::Task[packet.fetch(:task_id)].update(status: 'task.skipped')
    reader = Legion::Extensions::Scheduler::Client.new
    expect(reader.schedule_tasks(now: now + 47)).to include(success: true, recorded: 0)
    expect(slot.refresh.values).to include(status: 'task.skipped', completed_at: now + 47, delivered_at: nil)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id].last_run).to eq(now)
    expect(reader.schedule_tasks(now: now + 119)).to include(recorded: 0)
    expect(reader.schedule_tasks(now: now + 121)).to include(recorded: 1)
    expect(reader.schedule_tasks(now: now + 122)).to include(recorded: 0)
    expect(logs.where(task_id: slot.task_id).select_map(:status)).to eq(['task.skipped'])
    expect(slots.order(:id).select_map(:scheduled_at)).to eq([now, now + 120])
    expect(deliveries.map { |delivery| delivery.last[:task_id] }).to eq(slots.order(:id).select_map(:task_id))
  end

  it 'stops catch-up on the timed-out occurrence and still publishes the next independent schedule' do
    stalled = create_schedule(created: now - 180, overlap_policy: 'allow', misfire_policy: 'catch_up')
    other = create_schedule(name: 'other')
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **options|
      receipt = publish.call(**options)
      next receipt unless deliveries.last.last[:schedule_id] == stalled

      receipt.merge(status: :confirm_timeout, accepted: false)
    end
    result = client.schedule_tasks(now: now)
    expect(result).to include(success: false, recorded: 1)
    expect(result[:errors]).to contain_exactly(include(schedule_id: stalled))
    expect(deliveries.map { |delivery| delivery.last[:schedule_id] }).to contain_exactly(stalled, other)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.select_map(:schedule_id)).to eq([other])
    expect(client.schedule_tasks(now: now + 30)).to include(recorded: 0)
    expect(deliveries.size).to eq(2)
  end

  it 'resumes after a completed task outlives its delivery bookkeeping' do
    id = create_schedule
    logs = Legion::Extensions::Scheduler::Data::Model::ScheduleLog
    allow(logs).to receive(:create).and_raise(Sequel::DatabaseError, 'interrupted publisher')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(deliveries.size).to eq(1)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id][:last_run]).to be_nil
    allow(logs).to receive(:create).and_call_original
    Legion::Data::Model::Task.first.update(status: 'task.completed')

    restarted = Legion::Extensions::Scheduler::Client.new
    expect(restarted.schedule_tasks(now: now + 1)).to include(success: true, recorded: 0)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id][:last_run]).to eq(now)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first.values)
      .to include(status: 'task.completed', completed_at: now + 1, delivered_at: nil)
    expect(logs.select_map(:status)).to eq(['task.completed'])
    expect(restarted.schedule_tasks(now: now + 60)).to include(success: true, recorded: 1)
    expect(deliveries.size).to eq(2)
  end

  it 'keeps the outcome and newer cursor when confirmation arrives after a concurrent poll' do
    id = create_schedule
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **options|
      publish.call(**options).tap do
        next unless deliveries.one?

        Legion::Data::Model::Task.first.update(status: 'task.completed')
        expect(client.schedule_tasks(now: now + 60)).to include(success: true, recorded: 1)
      end
    end
    expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 1)
    first = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id).first
    expect(first.values).to include(status: 'task.completed', completed_at: now + 60, delivered_at: now)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id][:last_run]).to eq(now + 60)
    expect(deliveries.size).to eq(2)
  end

  it 'waits for the current task by default and records its outcome separately' do
    create_schedule
    expect(client.schedule_tasks(now: now)).to include(recorded: 1)
    expect(client.schedule_tasks(now: now + 60)).to include(recorded: 0)
    task = Legion::Data::Model::Task.first
    task.update(status: 'task.completed')
    expect(client.schedule_tasks(now: now + 61)).to include(recorded: 1)
    logs = Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(task_id: task.id).order(:id)
    expect(logs.select_map(%i[status success])).to eq([['dispatched', nil], ['task.completed', true]])
  end

  it 'anchors completed intervals to the final child task after a transformation' do
    create_schedule(interval_basis: 'completed')
    client.schedule_tasks(now: now)
    parent = Legion::Data::Model::Task.first
    parent.update(status: 'task.multiplied', updated: now + 1)
    child = Legion::Data::Model::Task.create(status: 'task.running', parent_id: parent.id)
    expect(client.schedule_tasks(now: now + 60)).to include(recorded: 0)
    child.update(status: 'task.completed', updated: now + 70)
    expect(client.schedule_tasks(now: now + 129)).to include(recorded: 0)
    expect(client.schedule_tasks(now: now + 130)).to include(recorded: 1)
  end

  %w[task.skipped task.cancelled task.failed].each do |status|
    it "preserves #{status} and starts the next interval after that terminal outcome" do
      create_schedule(interval_basis: 'completed')
      client.schedule_tasks(now: now)
      task = Legion::Data::Model::Task.first
      task.update(status: status, updated: now + 2)
      expect(client.schedule_tasks(now: now + 61)).to include(recorded: 0)
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first.values)
        .to include(status: status, completed_at: now + 2)
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(task_id: task.id).order(:id).select_map(:status))
        .to eq(['dispatched', status])
      expect(client.schedule_tasks(now: now + 62)).to include(recorded: 1)
    end
  end

  {
    %w[task.completed task.skipped]                => 'task.skipped',
    %w[skipped cancelled]                          => 'task.cancelled',
    %w[task.skipped task.cancelled task.exception] => 'task.failed'
  }.each do |statuses, expected|
    it "reports #{expected} for a multiplied task with #{statuses.join(', ')}" do
      create_schedule(interval_basis: 'completed')
      client.schedule_tasks(now: now)
      parent = Legion::Data::Model::Task.first
      parent.update(status: 'task.multiplied', updated: now)
      statuses.each do |status|
        Legion::Data::Model::Task.create(parent_id: parent.id, status: status, updated: now + 3)
      end
      expect(client.schedule_tasks(now: now + 4)).to include(recorded: 0)
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.first.values)
        .to include(status: expected, completed_at: now + 3)
      expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(task_id: parent.id).order(:id).select_map(:status))
        .to eq(['dispatched', expected])
      expect(client.schedule_tasks(now: now + 63)).to include(recorded: 1)
    end
  end

  it 'keeps unknown execution outcomes unresolved without logging them repeatedly' do
    create_schedule(interval_basis: 'completed')
    client.schedule_tasks(now: now)
    Legion::Data::Model::Task.first.update(status: 'task.unknown')
    expect(client.schedule_tasks(now: now + 60)).to include(recorded: 0)
    expect(client.schedule_tasks(now: now + 90)).to include(recorded: 0)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleLog.where(status: 'task.unknown').count).to eq(1)
  end

  it 'lets programming errors propagate' do
    create_schedule
    allow(Legion::Data::Model::Task).to receive(:create).and_raise(NoMethodError, 'missing API')
    expect { client.schedule_tasks(now: now) }.to raise_error(NoMethodError, /missing API/)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count).to eq(0)
  end

  it 'rolls back the claimed slot when the task cannot be saved' do
    id = create_schedule
    allow(Legion::Data::Model::Task).to receive(:create).and_raise(Sequel::DatabaseError, 'write failed')
    expect(client.schedule_tasks(now: now)).to include(success: false, recorded: 0)
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id].values).to include(last_run: nil, lock_version: 0)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'bounds fanout reconciliation using live settings without changing descendant outcomes' do
    create_schedule(interval_basis: 'completed')
    client.schedule_tasks(now: now)
    task = Legion::Data::Model::Task.first
    task.update(status: 'task.multiplied', updated: now)
    child = Legion::Data::Model::Task.create(parent_id: task.id, status: 'task.multiplied', updated: now)
    leaf = Legion::Data::Model::Task.create(parent_id: child.id, status: 'task.completed', updated: now)
    Legion::Settings.with_overlay(extensions: { scheduler: { execution: { max_depth: 1 } } }) do
      expect(client.schedule_tasks(now: now + 60)).to include(success: false, recorded: 0)
    end
    expect(leaf.refresh[:status]).to eq('task.completed')
    expect(client.schedule_tasks(now: now + 60)).to include(success: true, recorded: 1)
  end
end
