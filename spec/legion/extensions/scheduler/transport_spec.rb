# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/scheduler/transport/queues/schedule'

RSpec.describe Legion::Extensions::Scheduler::Transport::Queues::Schedule do
  subject(:queue) { described_class.new }

  it 'preserves the existing scheduler queue declaration on restart' do
    expect(queue.queue_name).to eq('scheduler.schedule')
    expect(queue.dlx_exchange_name).to eq('scheduler.dlx')
    expect(queue.queue_options).to eq(arguments: { 'x-single-active-consumer': true, 'x-message-ttl': 5000 }, auto_delete: false)
  end

  it 'uses the same configured lifetime for refresh publication and the existing queue' do
    Legion::Settings.with_overlay(extensions: { scheduler: { schedule_queue: { message_ttl_ms: 9000 } } }) do
      expect(queue.queue_options.fetch(:arguments).fetch(:'x-message-ttl')).to eq(9000)
      expect(Legion::Extensions::Scheduler::Transport::Messages::Refresh.new.expiration).to eq(9000)
    end
  end

  it 'publishes an explicit refresh without creating scheduled work' do
    deliveries = []
    queue.bind('lex.scheduler', routing_key: 'schedule')
    queue.subscribe(manual_ack: false) { |_info, _properties, payload| deliveries << Legion::JSON.load(payload) }
    client = Legion::Extensions::Scheduler::Client.new
    client.push_refresh
    expect(deliveries).to eq([{ function: 'refresh', runner_class: 'Legion::Extensions::Scheduler::Runners::Schedule' }])
    expect(client.refresh(**deliveries.first)).to be_nil
    expect(Legion::Data::Model::Task.count).to eq(0)
  end
end
