# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe Legion::Extensions::Scheduler::Client do
  let(:now) { Time.utc(2026, 10, 30, 12) }
  let(:function_id) do
    extension_id = Legion::Data::Model::Extension.insert(name: 'example', namespace: 'Legion::Extensions::Example', exchange: 'example')
    runner_id = Legion::Data::Model::Runner.insert(extension_id: extension_id, name: 'jobs', namespace: 'Legion::Extensions::Example::Runners::Jobs')
    Legion::Data::Model::Function.insert(runner_id: runner_id, name: 'perform')
  end
  let(:deliveries) { [] }

  before do
    queue = Legion::Transport::Connection.channel.queue_declare_without_recording_topology('scheduler-client-spec')
    queue.bind('example', routing_key: 'example.jobs.perform')
    queue.subscribe(manual_ack: false) { |_info, _properties, payload| deliveries << Legion::JSON.load(payload) }
  end

  it 'loads before a database is connected without lex-github or collector configuration' do
    script = <<~RUBY
      require 'legion/settings'
      Legion::Settings.loader = Legion::Settings::Loader.new
      require 'legion/extensions/scheduler/client'
      Legion::Extensions::Scheduler::Client.new
      abort 'unexpected GitHub dependency' if Gem.loaded_specs.key?('lex-github') || Legion::Extensions.const_defined?(:Github, false)
      abort 'unexpected collector defaults' if Legion::Extensions::Scheduler.default_settings.key?(:collector_recovery)
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, '-e', script)
    expect(status).to be_success, output
  end

  it 'actually uses the injected parser when deciding whether to dispatch' do
    parser = Class.new do
      def self.parse(_expression)
        Fugit.parse('2m')
      end
    end
    Legion::Extensions::Scheduler::Data::Model::Schedule.insert(name: 'injected-parser', function_id: function_id, cron: 'external syntax', created: now - 60,
                                                                last_run: now - 60)
    client = described_class.new(fugit: parser)
    expect(client.schedule_tasks(now: now)).to include(success: true, recorded: 0)
    expect(client.schedule_tasks(now: now + 60)).to include(success: true, recorded: 1)
  end

  it 'uses real settings overlays to skip missed intervals' do
    schedule_id = Legion::Extensions::Scheduler::Data::Model::Schedule.insert(name: 'overlay', function_id: function_id, interval: 60, created: now - 90)
    client = described_class.new
    Legion::Settings.with_overlay(extensions: { scheduler: { misfire_policy: 'skip', misfire_grace_seconds: 10 } }) do
      expect(client.schedule_tasks(now: now)).to include(recorded: 0, skipped: 1)
    end
    expect(Legion::Extensions::Scheduler::Data::Model::Schedule[id: schedule_id][:last_run]).to eq(now - 30)
    expect(deliveries).to be_empty
    expect(client.schedule_tasks(now: now + 30)[:recorded]).to eq(1)
  end

  it 'publishes direct submissions and returns plain persisted task hashes' do
    client = described_class.new
    first = client.send_task(function_id: function_id, args: { value: 7 })
    second = client.send_task(function_id: function_id, args: { value: 9 })
    expect(first).to include(success: true, task: a_kind_of(Hash))
    expect(second).to include(success: true, task: a_kind_of(Hash))
    expect(second[:task][:id]).not_to eq(first[:task][:id])
    expect(deliveries.map { |message| message[:args] }).to eq([{ value: 7 }, { value: 9 }])
    expect(Legion::Data::Model::Task.count).to eq(2)
  end

  it 'rejects missing targets before creating a task' do
    client = described_class.new
    expect { client.send_task(function_id: 999) }.to raise_error(ArgumentError, /target function/)
    expect(Legion::Data::Model::Task.count).to eq(0)
  end

  it 'forwards legacy metadata and business keywords without accepting an arbitrary route' do
    client = described_class.new
    client.send_task(function_id: function_id, function: 'other', value: 42, relationship_id: 17, debug: true,
                     routing_key: 'another.destination', task_id: 333, runner_class: 'Other')
    expect(deliveries).to contain_exactly(include(args: { value: 42 }, relationship_id: 17, debug: true,
                                                  function: 'perform', runner_class: 'Legion::Extensions::Example::Runners::Jobs'))
    expect(deliveries.first[:task_id]).to eq(Legion::Data::Model::Task.first.id)
  end

  it 'reuses a keyed submission without duplicating a delivery or changing its args' do
    client = described_class.new
    first = client.send_task(function_id: function_id, idempotency_key: 'same-request', args: { value: 7 })
    second = client.send_task(function_id: function_id, idempotency_key: 'same-request', args: { value: 9 })
    expect(first).to include(success: true, created: true, task: a_kind_of(Hash), status: 'schedule.recorded')
    expect(second).to include(success: true, created: false, task: first[:task])
    expect(deliveries).to contain_exactly(include(args: { value: 7 }))
  end

  it 'rejects an empty caller-provided key before dispatch' do
    expect { described_class.new.send_task(function_id: function_id, idempotency_key: '') }.to raise_error(ArgumentError, /idempotency_key/)
    expect(deliveries).to be_empty
  end
end
