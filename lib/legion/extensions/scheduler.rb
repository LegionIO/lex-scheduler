# frozen_string_literal: true

require 'legion/extensions/scheduler/version'
require 'legion/settings'
require 'legion/settings/helper'
require 'legion/transport/task/protocol'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Scheduler
      extend Legion::Extensions::Core if Legion::Extensions.const_defined? :Core, false

      class InvalidSchedule < ArgumentError; end

      OCCURRENCE_STATUSES = {
        recorded: 'schedule.recorded', delivered: 'schedule.delivered', skipped: 'schedule.skipped'
      }.freeze

      # Migrations 001-008 ship under scheduler/data/migrations; the reminder cop does not inspect the filesystem.
      def self.data_required? # rubocop:disable Legion/Extension/DataRequiredWithoutMigrations
        true
      end

      def self.default_settings
        {
          poll_interval_seconds:     1,
          schedule_queue:            { single_active_consumer: true, message_ttl_ms: 5000 },
          interval_basis:            'scheduled',
          overlap_policy:            'forbid',
          stale_queue_after_seconds: 300,
          execution:                 { max_depth: 100 },
          misfire_policy:            'coalesce',
          misfire_grace_seconds:     60,
          max_catch_up:              100,
          mode_schedule:             {
            active: (8..17).to_a, idle: (18..21).to_a,
            dream: [22, 23, 0, 1, 2, 3, 4, 5], maintenance: [6, 7]
          },
          modes:                     %w[active idle dream maintenance],
          default_mode:              'active',
          emergency_mode:            'active',
          emergency_patterns:        %w[extinction consent_violation],
          mode_cache_ttl_seconds:    3600,
          collector_recovery:        { enabled: true, grace_seconds: 600, max_age_seconds: 604_800, batch_size: 5 }
        }
      end
    end
  end
end

Legion::Settings.merge_settings(:extensions, scheduler: Legion::Extensions::Scheduler.default_settings)
