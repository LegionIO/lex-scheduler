# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Scheduler::Helpers::CollectorRecovery do
  subject(:client) { Legion::Extensions::Scheduler::Client.new }

  let(:now) { Time.utc(2026, 10, 30, 12) }
  let(:grace) { 600 }
  let(:collector_function_id) do
    ext = Legion::Data::Model::Extension.insert(name: 'github', namespace: 'Legion::Extensions::Github', exchange: 'github')
    runner = Legion::Data::Model::Runner.insert(extension_id: ext, name: 'technical_events',
                                                namespace: 'Legion::Extensions::Github::Runners::TechnicalEvents')
    Legion::Data::Model::Function.insert(runner_id: runner, name: 'collect')
  end

  let(:deliveries) { [] }
  let(:recovery_model) { Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery }
  let(:queue) { Legion::Transport::Connection.channel.queue_declare_without_recording_topology('collector-recovery-spec') }

  before do
    github = Module.new do
      def self.technical_repositories(policy:)
        policy.fetch(:repositories)
      end
    end
    stub_const('Legion::Extensions::Github', github)
    stub_const('Legion::Extensions::Github::Runners::TechnicalEvents', Module.new)
    Legion::Settings[:extensions][:scheduler][:collector_recovery] = {
      enabled: true, grace_seconds: grace, max_age_seconds: 604_800, batch_size: 5
    }
    # The GitHub extension's technical_events policy must also be enabled.
    Legion::Settings[:extensions][:github] = { technical_events: { enabled: true, repositories: ['LegionIO/LegionIO'] } }
    queue.bind('github', routing_key: 'github.technical_events.collect')
    queue.subscribe(manual_ack: false) { |_info, _props, payload| deliveries << Legion::JSON.load(payload) }
  end

  def stalled_envelope(schedule_id:, occurrence_id:, definition_version: 1)
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[schedule_id].values
    envelope = client.send(:schedule_envelope, function_id: collector_function_id, transformation: schedule[:transformation],
                                              expiration: schedule[:task_ttl], **client.send(:schedule_inputs, schedule: schedule))
    envelope.merge(schedule_id: schedule_id, occurrence_id: occurrence_id, definition_version: definition_version)
  end

  def create_stalled_poll(age: grace + 60, tenant_id: nil, definition_version: 1, **overrides)
    schedule_id = Legion::Extensions::Scheduler::Data::Model::Schedule.insert(
      name: 'github/collect', function_id: collector_function_id, interval: 60,
      overlap_policy: 'allow_one_stale', definition_version: definition_version,
      created: now - 3600,
      payload: Legion::JSON.dump({ repository: 'LegionIO/LegionIO' }),
      context: Legion::JSON.dump({}.merge(tenant_id ? { tenant_id: tenant_id } : {}))
    )

    occurrence = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
      schedule_id: schedule_id,
      occurrence_key: "schedule:#{schedule_id}:#{definition_version}:#{(now - age).getutc.iso8601(6)}",
      scheduled_at: now - age, recorded_at: now - age,
      status: Legion::Extensions::Scheduler::OCCURRENCE_STATUSES.fetch(:recorded)
    )

    envelope = stalled_envelope(schedule_id: schedule_id, occurrence_id: occurrence.id,
                                definition_version: definition_version)
    stored = envelope.merge(overlap_policy: 'allow_one_stale')

    task = Legion::Data::Model::Task.create(
      function_id: collector_function_id, status: 'task.queued',
      function_args: Legion::JSON.dump({ repository: 'LegionIO/LegionIO' }),
      payload: Legion::JSON.dump(stored), tenant_id: tenant_id,
      created: now - age,
      **overrides
    )

    occurrence.update(task_id: task.id)
    { schedule_id: schedule_id, task: task, occurrence: occurrence }
  end

  it 'admits and re-publishes a stalled collector poll without modifying the original task or occurrence' do
    stalled = create_stalled_poll
    task_before = stalled[:task].values.dup
    slot_before = stalled[:occurrence].values.dup

    result = client.schedule_tasks(now: now)
    expect(result[:recovery_publications]).to eq(1)
    expect(result[:errors]).to be_empty

    admission = recovery_model.first
    expect(admission.values).to include(
      task_id:       stalled[:task].id,
      schedule_id:   stalled[:schedule_id],
      occurrence_id: stalled[:occurrence].id,
      status:        'published',
      reply_mode:    'republish'
    )
    expect(Legion::JSON.load(admission.publication_result)).to include(accepted: true)

    expect(stalled[:task].refresh.values).to eq(task_before)
    expect(stalled[:occurrence].refresh.values).to eq(slot_before)

    expect(deliveries.size).to eq(1)
    expect(deliveries.first).to include(
      function: 'collect',
      task_id:  stalled[:task].id,
      args:     { repository: 'LegionIO/LegionIO' }
    )
    expect(deliveries.first).not_to have_key(:overlap_policy)
  end

  it 'recognizes a saved reply only for the same task in the optional GitHub owner' do
    task = create_stalled_poll(tenant_id: 'example').fetch(:task)
    expect(client.send(:collector_detect_reply_mode, task: task.values)).to eq('republish')
    feed = { pending_task_id: task.id }
    model = double('GitHub technical feeds')
    stub_const('Legion::Extensions::Github::Data::Model::GithubTechnicalFeed', model)
    allow(model).to receive(:where).with({ tenant_id: 'example', repository: 'LegionIO/LegionIO' }).and_return([feed])

    expect(client.send(:collector_detect_reply_mode, task: task.values)).to eq('saved_reply')
    feed[:pending_task_id] = task.id + 1
    expect(client.send(:collector_detect_reply_mode, task: task.values)).to eq('republish')
  end

  it 'does not admit a task already admitted for recovery on a subsequent tick' do
    create_stalled_poll
    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(1)
    expect(deliveries.size).to eq(1)

    # Second tick with enough age should not re-admit.
    client.schedule_tasks(now: now + grace + 1)
    expect(recovery_model.count).to eq(1)
    expect(deliveries.size).to eq(1)
  end

  it 'preserves unknown publication as unknown after confirm_timeout without re-raising' do
    stalled = create_stalled_poll
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :confirm_timeout, accepted: false)

    result = client.schedule_tasks(now: now)
    expect(result[:recovery_unknown]).to eq(1)
    expect(result).not_to have_key(:recovery_publications)
    expect(result[:errors]).to be_empty

    admission = recovery_model.first
    expect(admission.status).to eq('unknown')
    expect(Legion::JSON.load(admission.publication_result)).to include(status: 'confirm_timeout')
    expect(stalled[:task].refresh.status).to eq('task.queued')
  end

  it 'marks publication as failed after a definite nack rejection' do
    stalled = create_stalled_poll
    allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :nacked, accepted: false)

    result = client.schedule_tasks(now: now)
    admission = recovery_model.first
    expect(admission.status).to eq('failed')
    expect(result[:errors]).to include(include(task_id: stalled[:task].id, recovery: true))
  end

  it 'retries a stale admitted record left by a prior crash' do
    stalled = create_stalled_poll
    recovery_model.create(
      task_id: stalled[:task].id, schedule_id: stalled[:schedule_id],
      occurrence_id: stalled[:occurrence].id,
      original_task: '{}', original_occurrence: '{}',
      envelope: stalled[:task].payload,
      status: 'admitted', reply_mode: 'republish',
      admitted_at: now - grace - 1
    )

    result = client.schedule_tasks(now: now)
    expect(result[:recovery_publications]).to eq(1)
    expect(recovery_model.first.status).to eq('published')
    expect(deliveries.size).to eq(1)
  end

  it 'marks a stale publishing record as unknown after the grace period' do
    stalled = create_stalled_poll
    recovery_model.create(
      task_id: stalled[:task].id, schedule_id: stalled[:schedule_id],
      occurrence_id: stalled[:occurrence].id,
      original_task: '{}', original_occurrence: '{}',
      envelope: stalled[:task].payload,
      status: 'publishing', reply_mode: 'republish',
      admitted_at: now - grace - 1, publication_started_at: now - grace - 1
    )

    client.schedule_tasks(now: now)
    expect(recovery_model.first.status).to eq('unknown')
    expect(deliveries).to be_empty
  end

  it 'fails a stale admitted record whose task is no longer queued' do
    stalled = create_stalled_poll
    recovery_model.create(
      task_id: stalled[:task].id, schedule_id: stalled[:schedule_id],
      occurrence_id: stalled[:occurrence].id,
      original_task: '{}', original_occurrence: '{}',
      envelope: stalled[:task].payload,
      status: 'admitted', reply_mode: 'republish',
      admitted_at: now - grace - 1
    )
    stalled[:task].update(status: 'task.completed')

    client.schedule_tasks(now: now)
    admission = recovery_model.first
    expect(admission.status).to eq('failed')
    expect(deliveries.map { |message| message[:task_id] }).not_to include(stalled[:task].id)
    expect(stalled[:task].refresh.status).to eq('task.completed')
  end

  it 'does not admit tasks for non-collector functions' do
    ext = Legion::Data::Model::Extension.insert(name: 'other', namespace: 'Other::Extension', exchange: 'other')
    runner = Legion::Data::Model::Runner.insert(extension_id: ext, name: 'jobs', namespace: 'Other::Runners::Jobs')
    func = Legion::Data::Model::Function.insert(runner_id: runner, name: 'perform')

    schedule_id = Legion::Extensions::Scheduler::Data::Model::Schedule.insert(
      name: 'other/job', function_id: func, interval: 60, overlap_policy: 'allow_one_stale',
      created: now - 3600
    )
    occurrence = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
      schedule_id: schedule_id, occurrence_key: "schedule:#{schedule_id}:1:#{(now - 700).iso8601(6)}",
      scheduled_at: now - 700, recorded_at: now - 700, status: 'schedule.recorded'
    )
    task = Legion::Data::Model::Task.create(function_id: func, status: 'task.queued')
    occurrence.update(task_id: task.id)

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
  end

  it 'does not admit tasks within the grace period' do
    create_stalled_poll(age: grace - 60)
    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
  end

  it 'does not admit tasks with results, parents, or cancellations' do
    poll_a = create_stalled_poll
    poll_a[:task].update(results: '{"success":true}')

    poll_b = create_stalled_poll
    poll_b[:task].update(parent_id: poll_a[:task].id)

    poll_c = create_stalled_poll
    poll_c[:task].update(cancelled_at: now)

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'limits the batch size per tick and processes remaining on subsequent ticks' do
    4.times { create_stalled_poll }
    Legion::Settings[:extensions][:scheduler][:collector_recovery][:batch_size] = 2

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(2)
    expect(deliveries.size).to eq(2)

    client.schedule_tasks(now: now + 1)
    expect(recovery_model.count).to eq(4)
    expect(deliveries.size).to eq(4)
  end

  it 'skips recovery when disabled' do
    create_stalled_poll
    Legion::Settings[:extensions][:scheduler][:collector_recovery][:enabled] = false
    result = client.schedule_tasks(now: now)
    expect(result).not_to have_key(:recovery_publications)
    expect(recovery_model.count).to eq(0)
  end

  it 'skips recovery when the collector extension is not loaded' do
    create_stalled_poll
    hide_const('Legion::Extensions::Github::Runners::TechnicalEvents')
    result = client.schedule_tasks(now: now)
    expect(result).not_to have_key(:recovery_publications)
    expect(recovery_model.count).to eq(0)
  end

  it 'skips recovery when the GitHub technical events policy is disabled' do
    create_stalled_poll
    Legion::Settings[:extensions][:github] = { technical_events: { enabled: false } }
    result = client.schedule_tasks(now: now)
    expect(result).not_to have_key(:recovery_publications)
    expect(recovery_model.count).to eq(0)
  end

  it 'preserves the immutable original task and occurrence snapshots in the admission' do
    stalled = create_stalled_poll(tenant_id: 'sample')
    client.schedule_tasks(now: now)
    admission = recovery_model.first

    original_task = Legion::JSON.load(admission.original_task)
    expect(original_task[:id]).to eq(stalled[:task].id)
    expect(original_task[:status]).to eq('task.queued')
    expect(original_task[:tenant_id]).to eq('sample')

    original_occ = Legion::JSON.load(admission.original_occurrence)
    expect(original_occ[:slot_id]).to eq(stalled[:occurrence].id)
    expect(original_occ[:slot_status]).to eq('schedule.recorded')
    expect(original_occ[:slot_delivered_at]).to be_nil
  end

  it 'rejects an envelope whose definition_version does not match the schedule' do
    stalled = create_stalled_poll
    envelope = Legion::JSON.load(stalled[:task].payload)
    envelope[:definition_version] = 999
    stalled[:task].update(payload: Legion::JSON.dump(envelope))

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'rejects an envelope whose occurrence_id does not match the slot' do
    stalled = create_stalled_poll
    envelope = Legion::JSON.load(stalled[:task].payload)
    envelope[:occurrence_id] = 999_999
    stalled[:task].update(payload: Legion::JSON.dump(envelope))

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
  end

  it 'does not admit schedules without allow_one_stale overlap policy' do
    stalled = create_stalled_poll
    Legion::Extensions::Scheduler::Data::Model::Schedule.where(id: stalled[:schedule_id])
                                                        .update(overlap_policy: 'forbid')

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
  end

  it 'does not admit tasks from inactive schedules' do
    stalled = create_stalled_poll
    Legion::Extensions::Scheduler::Data::Model::Schedule.where(id: stalled[:schedule_id]).update(active: false)

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
  end

  it 'orders by task_id for deterministic bounded progress' do
    ids = Array.new(3) { create_stalled_poll[:task].id }
    Legion::Settings[:extensions][:scheduler][:collector_recovery][:batch_size] = 2

    client.schedule_tasks(now: now)
    admitted = recovery_model.order(:task_id).select_map(:task_id)
    expect(admitted).to eq(ids.sort.first(2))
  end

  it 'does not modify the original occurrence status or delivery timestamp' do
    stalled = create_stalled_poll
    before_values = stalled[:occurrence].values.dup

    client.schedule_tasks(now: now)
    expect(stalled[:occurrence].refresh.values).to eq(before_values)
  end

  it 'validates the recovery policy before scanning' do
    create_stalled_poll
    %i[grace_seconds batch_size max_age_seconds].each do |key|
      Legion::Settings[:extensions][:scheduler][:collector_recovery] = {
        enabled: true, grace_seconds: 600, max_age_seconds: 86_400, batch_size: 5, key => 0
      }
      expect { client.schedule_tasks(now: now) }.to raise_error(ArgumentError, /collector_recovery/)
    end
    expect(recovery_model.count).to eq(0)
  end

  it 'does not re-publish when the task is consumed between scan and admission' do
    stalled = create_stalled_poll
    allow(Legion::Data::Model::Task).to receive(:where).and_wrap_original do |original, **args|
      result = original.call(**args)
      stalled[:task].update(status: 'task.running') if args[:id] == stalled[:task].id && args[:status] == 'task.queued'
      result
    end

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'recovers an opted-in stalled collector while leaving an ordinary schedule untouched through schedule_tasks' do
    # Stalled collector poll — eligible for recovery.
    stalled = create_stalled_poll

    # Ordinary non-collector schedule with the same overlap policy — must NOT be recovered.
    other_ext = Legion::Data::Model::Extension.insert(name: 'jobs', namespace: 'Other::Extension', exchange: 'jobs')
    other_runner = Legion::Data::Model::Runner.insert(extension_id: other_ext, name: 'work', namespace: 'Other::Runners::Work')
    other_func = Legion::Data::Model::Function.insert(runner_id: other_runner, name: 'perform')
    other_sched = Legion::Extensions::Scheduler::Data::Model::Schedule.insert(
      name: 'other/job', function_id: other_func, interval: 60, overlap_policy: 'allow_one_stale',
      created: now - 3600, definition_version: 1
    )
    other_occ = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
      schedule_id: other_sched, occurrence_key: "schedule:#{other_sched}:1:#{(now - 700).iso8601(6)}",
      scheduled_at: now - 700, recorded_at: now - 700, status: 'schedule.recorded'
    )
    other_task = Legion::Data::Model::Task.create(function_id: other_func, status: 'task.queued',
                                                  function_args: '{}', payload: '{}')
    other_occ.update(task_id: other_task.id)
    other_task_before = other_task.values.dup
    other_occ_before = other_occ.values.dup

    # Run the full ordinary schedule_tasks path.
    result = client.schedule_tasks(now: now)

    # Recovery published only the stalled collector task.
    expect(result[:recovery_publications]).to eq(1)
    expect(deliveries.size).to eq(1)
    expect(deliveries.first[:task_id]).to eq(stalled[:task].id)
    expect(recovery_model.count).to eq(1)
    expect(recovery_model.first.task_id).to eq(stalled[:task].id)

    # Ordinary job untouched.
    expect(other_task.refresh.values).to eq(other_task_before)
    expect(other_occ.refresh.values).to eq(other_occ_before)
  end

  it 'prevents duplicate publication when two ticks race on the CAS transition' do
    stalled = create_stalled_poll
    admission = recovery_model.create(
      task_id: stalled[:task].id, schedule_id: stalled[:schedule_id],
      occurrence_id: stalled[:occurrence].id,
      original_task: '{}', original_occurrence: '{}',
      envelope: stalled[:task].payload,
      status: 'admitted', reply_mode: 'republish',
      admitted_at: now - grace - 1
    )

    stale = admission.values.dup
    envelope = Legion::JSON.load(stale[:envelope])
    interleaved = false
    allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |original, **args|
      unless interleaved
        interleaved = true
        # The second tick read the admission before the first tick claimed it.
        client.send(:collector_attempt_publication, admission: stale, envelope: envelope,
                                                    task_id: stalled[:task].id, now: now)
      end
      original.call(**args)
    end

    result = client.schedule_tasks(now: now)
    expect(interleaved).to be(true)
    expect(result[:recovery_publications]).to eq(1)
    expect(admission.refresh.status).to eq('published')
    expect(deliveries.map { |message| message[:task_id] }).to eq([stalled[:task].id])
  end

  it 'rejects admission when the task payload is rewritten between scan and claim' do
    stalled = create_stalled_poll
    original_payload = stalled[:task].payload

    intercepted = false
    allow(Legion::Data::Model::Task).to receive(:where).and_wrap_original do |original, **args|
      result = original.call(**args)
      if !intercepted && args[:id] == stalled[:task].id && args[:payload] == original_payload
        intercepted = true
        stalled[:task].update(payload: Legion::JSON.dump({ function: 'score', args: {} }))
      end
      result
    end

    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'rejects a stale admission whose schedule was deactivated before its first send' do
    stalled = create_stalled_poll
    recovery_model.create(
      task_id: stalled[:task].id, schedule_id: stalled[:schedule_id],
      occurrence_id: stalled[:occurrence].id,
      original_task: '{}', original_occurrence: '{}',
      envelope: stalled[:task].payload,
      status: 'admitted', reply_mode: 'republish',
      admitted_at: now - grace - 1
    )
    Legion::Extensions::Scheduler::Data::Model::Schedule.where(id: stalled[:schedule_id]).update(active: false)

    client.schedule_tasks(now: now)
    expect(recovery_model.first.status).to eq('failed')
    expect(deliveries).to be_empty
  end

  it 'covers stalled polls within the configured seven-day recovery window' do
    create_stalled_poll(age: 4 * 86_400)
    result = client.schedule_tasks(now: now)
    expect(result[:recovery_publications]).to eq(1)
    expect(recovery_model.first.status).to eq('published')
  end

  it 'does not republish a collector after its repository is removed from the tracked set' do
    create_stalled_poll
    Legion::Settings[:extensions][:github][:technical_events][:repositories] = []
    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'rejects a stored envelope that adds a transformation to the original read-only poll' do
    stalled = create_stalled_poll
    envelope = Legion::JSON.load(stalled[:task].payload).merge(transformation: { result: 'unused' })
    stalled[:task].update(payload: Legion::JSON.dump(envelope))
    client.schedule_tasks(now: now)
    expect(recovery_model.count).to eq(0)
    expect(deliveries).to be_empty
  end

  it 'refuses a stale admission when its occurrence no longer belongs to the original task' do
    first = create_stalled_poll
    second = create_stalled_poll
    recovery_model.create(task_id: first[:task].id, schedule_id: first[:schedule_id],
                          occurrence_id: first[:occurrence].id, original_task: '{}', original_occurrence: '{}',
                          envelope: first[:task].payload, status: 'admitted', reply_mode: 'republish',
                          admitted_at: now - grace - 1)
    first[:occurrence].update(task_id: second[:task].id)
    client.schedule_tasks(now: now)
    expect(recovery_model.where(task_id: first[:task].id).first.status).to eq('failed')
    expect(deliveries.map { |message| message[:task_id] }).not_to include(first[:task].id)
    expect(first[:task].refresh.status).to eq('task.queued')
  end

  it 'shares one batch budget between resumed admissions and newly stalled polls' do
    first = create_stalled_poll
    second = create_stalled_poll
    recovery_model.create(task_id: first[:task].id, schedule_id: first[:schedule_id],
                          occurrence_id: first[:occurrence].id, original_task: '{}', original_occurrence: '{}',
                          envelope: first[:task].payload, status: 'admitted', reply_mode: 'republish',
                          admitted_at: now - grace - 1)
    Legion::Settings[:extensions][:scheduler][:collector_recovery][:batch_size] = 1
    client.schedule_tasks(now: now)
    expect(deliveries.map { |message| message[:task_id] }).to eq([first[:task].id])
    client.schedule_tasks(now: now)
    expect(deliveries.map { |message| message[:task_id] }).to eq([first[:task].id, second[:task].id])
  end
end
