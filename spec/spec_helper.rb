# frozen_string_literal: true

ENV['LEGION_MODE'] = 'lite'

require 'bundler/setup'
require 'fileutils'
require 'tmpdir'
require 'legion/logging'
require 'legion/settings'
Legion::Settings.loader = Legion::Settings::Loader.new
require 'legion/json'
require 'legion/data'
require 'legion/cache'
require 'sequel/extensions/migration'

Legion::Logging.setup(level: 'fatal', async: false)
Sequel.default_timezone = :utc

SCHEDULER_SPEC_DIRECTORY = Dir.mktmpdir('lex-scheduler-spec')
SCHEDULER_SPEC_DB = Sequel.sqlite(File.join(SCHEDULER_SPEC_DIRECTORY, 'scheduler.sqlite3'), max_connections: 4, timeout: 5000)
Legion::Data::Connection.sequel = SCHEDULER_SPEC_DB
Sequel::Model.db = SCHEDULER_SPEC_DB

# Apply real task and scheduler migrations, excluding unrelated PostgreSQL-only integrations.
%w[identity_principals identities].each do |table|
  SCHEDULER_SPEC_DB.create_table(table.to_sym) { primary_key :id }
end
data_migrations = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
%w[004_add_extensions 005_add_runners 006_add_functions 008_add_tasks 009_add_digital_workers 021_add_archive_tables
   024_add_tenant_partition_columns 031_add_task_depth
   032_add_task_cancelled_at 033_add_task_delay 049_add_remote_invocable_to_functions
   057_add_routing_key_to_runners 059_create_chains 075_add_task_idempotency].each do |migration|
  load File.join(data_migrations, "#{migration}.rb")
  Sequel::Migration.descendants.pop.apply(SCHEDULER_SPEC_DB, :up)
end
scheduler_migrations = File.expand_path('../lib/legion/extensions/scheduler/data/migrations', __dir__)
Sequel::Migrator.run(SCHEDULER_SPEC_DB, scheduler_migrations)

require 'legion/data/models/function'
require 'legion/data/models/chain'
require 'legion/data/models/runner'
require 'legion/data/models/extension'
require 'legion/data/models/task'
require 'legion/transport'
require 'legion/extensions/scheduler'
require 'legion/extensions/scheduler/data/models/schedule'
require 'legion/extensions/scheduler/data/models/schedule_log'
require 'legion/extensions/scheduler/data/models/schedule_occurrence'
require 'legion/extensions/scheduler/data/models/schedule_collector_recovery'
require 'legion/extensions/scheduler/client'

Legion::Transport::Spool.setup(directory: File.join(SCHEDULER_SPEC_DIRECTORY, 'spool'))
Legion::Transport::Connection.setup

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |expectations| expectations.syntax = :expect }
  config.before(:suite) do
    # Standalone specs supply the settings mixin that LegionIO injects when building runners.
    Legion::Extensions::Scheduler::Runners.constants(false).each do |name|
      Legion::Extensions::Scheduler::Runners.const_get(name, false).include(Legion::Settings::Helper)
    end
  end
  config.before do
    Legion::Transport::Local.reset!
    Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.dataset.delete
    Legion::Extensions::Scheduler::Data::Model::ScheduleLog.dataset.delete
    Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.dataset.delete
    Legion::Extensions::Scheduler::Data::Model::Schedule.dataset.delete
    Legion::Data::Model::Task.dataset.delete
    Legion::Data::Model::Chain.dataset.delete
    Legion::Data::Model::Function.dataset.delete
    Legion::Data::Model::Runner.dataset.delete
    Legion::Data::Model::Extension.dataset.delete
    Legion::Settings[:extensions][:scheduler] = Legion::Extensions::Scheduler.default_settings
    Legion::Settings[:transport][:messages][:encrypt] = false
  end
  config.after(:suite) do
    Legion::Transport::Connection.shutdown
    Legion::Cache.shutdown if Legion::Cache.connected?
    SCHEDULER_SPEC_DB.disconnect
    FileUtils.remove_entry(SCHEDULER_SPEC_DIRECTORY)
  end
end
