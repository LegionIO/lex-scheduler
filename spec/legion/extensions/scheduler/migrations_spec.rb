# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Scheduler schema compatibility' do
  let(:database) { Sequel.sqlite }
  let(:path) { File.expand_path('../../../../lib/legion/extensions/scheduler/data/migrations', __dir__) }
  let(:schedules) { Class.new(Sequel::Model(database.from(:schedules))) }
  let(:occurrences) { Class.new(Sequel::Model(database.from(:schedule_occurrences))) }
  let(:recoveries) { Class.new(Sequel::Model(database.from(:schedule_collector_recoveries))) }

  before do
    database.create_table(:functions) { primary_key :id }
    database.create_table(:tasks) { primary_key :id }
  end

  after { database.disconnect }

  it 'installs the full schema including collector recovery on a new database' do
    expect(Sequel::Migrator.run(database, path)).to eq(9)
    schedule = schedules.create(name: 'first', interval: 120)
    expect(schedule.values).to include(lock_version: 0, definition_version: 1, context: nil, misfire_policy: nil)
    expect(occurrences.count).to eq(0)
    expect(recoveries.count).to eq(0)
    expect(database.indexes(:schedule_collector_recoveries).values).to include(include(columns: [:task_id], unique: true))
    expect(database.indexes(:schedule_collector_recoveries).values).to include(include(columns: [:occurrence_id], unique: true))
  end

  it 'keeps a saved recovery receipt intact when migrations run again at 009' do
    Sequel::Migrator.run(database, path, target: 9)
    receipt = recoveries.create(schedule_id: 1, task_id: 2, occurrence_id: 3, status: 'unknown', reply_mode: 'saved_reply',
                                original_task: '{"id":2}', original_occurrence: '{"slot_id":3}', envelope: '{"occurrence_id":3}',
                                admitted_at: Time.utc(2026, 12, 28), publication_result: '{"status":"confirm_timeout"}')
    expect(Sequel::Migrator.run(database, path)).to eq(9)
    expect(recoveries[receipt.id].values).to eq(receipt.values)
  end

  it 'preserves definitions and dispatches already written with the main 007 migration' do
    Sequel::Migrator.run(database, path, target: 7)
    schedule = schedules.create(name: 'existing', definition_version: 2, interval_basis: 'completed', interval: 60)
    occurrence = occurrences.create(schedule_id: schedule.id, occurrence_key: 'keep', scheduled_at: Time.now,
                                    recorded_at: Time.now, status: 'schedule.recorded')
    expect(Sequel::Migrator.run(database, path)).to eq(9)
    expect(schedules[schedule.id].values).to eq(schedule.values)
    expect(occurrences[occurrence.id].values).to eq(occurrence.values)
  end

  it 'upgrades the context-only development 007 without dropping existing rows or metadata' do
    Sequel::Migrator.run(database, path, target: 6)
    database.alter_table(:schedules) do
      add_column :context, String, text: true
      add_column :misfire_policy, String
    end
    schedule = schedules.create(name: 'development', interval: 60, context: '{"debug":true}', misfire_policy: 'skip')
    expect(Sequel::Migrator.run(database, path, current: 7)).to eq(9)
    expect(schedules[schedule.id].values).to include(schedule.values.merge(lock_version: 0, definition_version: 1))
    expect(database.schema(:schedules).map(&:first)).to include(:interval_basis, :overlap_policy)
    expect(database.indexes(:schedule_occurrences).values).to include(include(unique: true, columns: [:occurrence_key]))
    expect(occurrences.count).to eq(0)
  end
end
