# frozen_string_literal: true

require 'fugit'
require 'time'
require 'legion/extensions/scheduler'
require 'legion/json/helper'
require 'legion/data'
require 'legion/data/helper'

module Legion
  module Extensions
    module Scheduler
      module Helpers
        module Schedule
          include Legion::Logging::Helper
          include Legion::Transport::Task::Protocol::Helper
          include Legion::Data::Helper
          include Legion::JSON::Helper

          private

          def scheduled_origin?(fields:)
            fields.transform_keys(&:to_sym).slice(:chain_id, :schedule_id, :occurrence_id, :definition_version, :entry_binding).compact.any?
          end

          def models_class
            Legion::Extensions::Scheduler::Data::Model
          end

          def schedule_policy(schedule:)
            policy = { basis:   schedule[:interval_basis] || settings[:interval_basis],
                       overlap: schedule[:overlap_policy] || settings[:overlap_policy],
                       misfire: schedule[:misfire_policy] || settings[:misfire_policy] }
            raise Legion::Extensions::Scheduler::InvalidSchedule, 'unsupported interval_basis' unless %w[scheduled completed].include?(policy[:basis])
            unless %w[allow forbid allow_one_stale].include?(policy[:overlap])
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'unsupported overlap_policy'
            end
            raise Legion::Extensions::Scheduler::InvalidSchedule, 'unsupported misfire_policy' unless %w[coalesce skip catch_up].include?(policy[:misfire])

            validate_stale_overlap!(schedule: schedule, policy: policy) if policy[:overlap] == 'allow_one_stale'
            unless settings[:max_catch_up].is_a?(Integer) && settings[:max_catch_up].positive?
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'max_catch_up must be a positive Integer'
            end
            unless settings[:misfire_grace_seconds].is_a?(Numeric) && settings[:misfire_grace_seconds] >= 0
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'misfire_grace_seconds must be nonnegative'
            end

            policy
          end

          def validate_stale_overlap!(schedule:, policy:)
            unless schedule[:overlap_policy] == 'allow_one_stale' && schedule[:interval] && policy[:basis] == 'scheduled' &&
                   policy[:misfire] == 'coalesce' && !schedule_transform?(template: schedule[:transformation])
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'allow_one_stale requires a direct, coalescing scheduled interval with explicit opt-in'
            end

            seconds = settings[:stale_queue_after_seconds]
            return if seconds.is_a?(Integer) && seconds.positive?

            raise Legion::Extensions::Scheduler::InvalidSchedule, 'stale_queue_after_seconds must be a positive Integer'
          end

          def schedule_parse(schedule:)
            interval = schedule[:interval]
            cron = schedule[:cron]
            if interval
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'specify interval or cron, not both' unless cron.nil? || cron.empty?
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'interval must be a positive Integer' unless interval.is_a?(Integer) && interval.positive?

              return interval
            end
            raise Legion::Extensions::Scheduler::InvalidSchedule, 'cron must be a nonempty String' unless cron.is_a?(String) && !cron.strip.empty?

            parsed = (@fugit || Fugit).parse(cron)
            return parsed.to_sec if parsed.respond_to?(:to_sec) && parsed.to_sec.positive?
            return parsed if parsed.respond_to?(:previous_time) && parsed.respond_to?(:next_time)
            return parsed if parsed.respond_to?(:to_t)

            raise Legion::Extensions::Scheduler::InvalidSchedule, "invalid schedule expression: #{cron.inspect}"
          end

          def schedule_key_prefix(schedule:)
            "schedule:#{schedule[:id]}:#{schedule[:definition_version]}:"
          end

          def schedule_due_times(schedule:, parsed:, policy:, now:, latest: nil)
            if policy[:basis] == 'completed'
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'completed intervals require a duration' unless parsed.is_a?(Numeric)

              if latest && latest[:task_id]
                return [] unless latest[:completed_at]

                due = latest[:completed_at].to_time + parsed
                return due <= now ? [due] : []
              end
            end

            # The API and MCP use the Unix epoch as the never-run sentinel.
            schedule = schedule.merge(last_run: nil) if schedule[:last_run]&.to_time == Time.at(0)
            return schedule_one_shot_times(schedule: schedule, due: parsed.to_t, latest: latest, now: now) if parsed.respond_to?(:to_t)

            anchor = (schedule[:last_run] || schedule[:created]).to_time
            if parsed.is_a?(Numeric)
              due = schedule[:last_run] ? anchor + parsed : anchor
              schedule_interval_times(due: due, interval: parsed, misfire: policy[:misfire], now: now)
            else
              schedule_cron_times(schedule: schedule, cron: parsed, anchor: anchor, misfire: policy[:misfire], now: now)
            end
          end

          def schedule_one_shot_times(schedule:, due:, latest:, now:)
            return [] if due > now
            return [] if latest && latest[:occurrence_key].start_with?(schedule_key_prefix(schedule: schedule))
            # Schedules that already ran on 0.3 only have a cursor.
            return [] if !latest && schedule[:last_run] && schedule[:last_run].to_time >= due

            [due]
          end

          def schedule_interval_times(due:, interval:, misfire:, now:)
            return [] if due > now
            return [due + (((now - due) / interval).floor * interval)] unless misfire == 'catch_up'

            count = [((now - due) / interval).floor + 1, settings[:max_catch_up]].min
            Array.new(count) { |index| due + (index * interval) }
          end

          def schedule_cron_times(schedule:, cron:, anchor:, misfire:, now:)
            previous = cron.previous_time(now + 1).to_t
            return [] if previous < anchor || (schedule[:last_run] && previous <= anchor)
            return [previous] unless misfire == 'catch_up'

            times = []
            cursor = schedule[:last_run] ? anchor : anchor - Rational(1, 1_000_000)
            settings[:max_catch_up].times do
              cursor = cron.next_time(cursor).to_t
              break if cursor > now

              times << cursor
            end
            times
          end

          def schedule_json_hash(value:, field:)
            parsed = value.nil? ? {} : json_load(value)
            raise Legion::Extensions::Scheduler::InvalidSchedule, "schedule #{field} must decode to a Hash" unless parsed.is_a?(Hash)

            parsed
          end

          def schedule_inputs(schedule:)
            args = schedule_json_hash(value: schedule[:payload], field: :payload)
            context = schedule_json_hash(value: schedule[:context], field: :context)
            raise Legion::Extensions::Scheduler::InvalidSchedule, 'schedule context cannot supply an entry binding' if context.key?(:entry_binding)

            # 0.3 accepted a wrapped argument hash. Only debug may be forwarded
            # from that format. The stored function still owns the route.
            if args[:args].is_a?(Hash) && (args.keys - %i[args debug function function_id runner_class]).empty?
              context = args.slice(:debug).merge(context)
              args = args[:args]
            end
            schedule_root_context!(context: context) unless context[:chain_id].nil?
            { args: args, context: context }
          end

          def schedule_root_context!(context:)
            unless context[:chain_id].is_a?(Integer) && context[:chain_id].positive?
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'schedule chain_id must be a positive integer'
            end
            if context.slice(:task_id, :schedule_id, :occurrence_id, :definition_version, :attempt_id, :execution_token,
                             :parent_id, :master_id, :relationship_id).compact.any?
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'schedule context conflicts with root identity'
            end
            unless context[:tenant_id].nil? || context[:tenant_id].is_a?(String)
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'schedule tenant_id must be a string'
            end

            context[:depth] = 0 if context[:depth].nil?
          end

          def schedule_envelope(function_id:, args:, context:, transformation:, expiration:)
            function = Legion::Data::Model::Function[function_id]
            raise Legion::Extensions::Scheduler::InvalidSchedule, "schedule target function #{function_id.inspect} does not exist" unless function

            runner = function.runner
            extension = runner&.extension
            unless function[:active] && function[:remote_invocable] && runner&.[](:active) && extension&.[](:active)
              raise Legion::Extensions::Scheduler::InvalidSchedule, "schedule target function #{function_id} is disabled or local-only"
            end

            metadata = Legion::Transport::Task::Protocol::METADATA_FIELDS
            options = context.transform_keys(&:to_sym).slice(*metadata)
            options = options.except(:task_id, :attempt_id, :execution_token, :schedule_id, :occurrence_id, :definition_version)
            options.merge!(function_id: function_id, function: function.values[:name], args: args)
            options[:runner_class] = runner[:namespace]
            options[:runner_routing_key] = "#{schedule_route_prefix(runner: runner, extension: extension)}.#{function[:name]}"
            options[:routing_key] = options[:runner_routing_key]
            options[:expiration] = expiration unless expiration.nil?
            if schedule_transform?(template: transformation)
              options[:transformation] = transformation
              options[:routing_key] = task_route(name: :transform)
            end
            schedule_validate_source!(context: context, options: options, function: function, runner: runner, extension: extension) if options[:chain_id]
            options
          end

          def schedule_route_prefix(runner:, extension:)
            return runner[:routing_key] unless runner[:routing_key].to_s.strip.empty?

            exchange = extension[:exchange].to_s.strip.empty? ? extension[:name] : extension[:exchange]
            queue = runner[:queue].to_s.strip.empty? ? runner[:name] : runner[:queue]
            "#{exchange}.#{queue}"
          end

          def schedule_validate_source!(context:, options:, function:, runner:, extension:)
            target = options.slice(:function_id, :function, :runner_class, :runner_routing_key, :routing_key)
            target[:runner_id] = runner.id
            target[:exchange] = extension[:exchange]
            return if context.slice(*target.keys).all? { |key, value| target[key] == value } &&
                      [function, runner, extension].all? { |row| row[:tenant_id].nil? || row[:tenant_id] == options[:tenant_id] }

            raise Legion::Extensions::Scheduler::InvalidSchedule, 'schedule source target or tenant mismatch'
          end

          def schedule_transform?(template:)
            case template
            when nil then false
            when String then !template.strip.empty?
            when Array, Hash then !template.empty?
            else raise Legion::Extensions::Scheduler::InvalidSchedule, 'transformation must be a String, Hash or Array'
            end
          end

          def schedule_task_values(options:, overlap_policy: nil)
            status = task_status(name: options.key?(:transformation) ? :transformer_queued : :queued)
            payload = options
            if options[:chain_id]
              type = options.key?(:transformation) ? :transform : :dynamic
              payload = options.slice(:schedule_id, :occurrence_id, :definition_version, :chain_id, :tenant_id, :function_id, :function, :runner_class)
              payload[:message_type] = Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(type)
              payload[:options] = options
            end
            payload = payload.merge(overlap_policy: overlap_policy) if overlap_policy == 'allow_one_stale'
            values = { function_id: options[:function_id], status: status,
                       function_args: json_dump(options[:args]), payload: json_dump(payload) }
            %i[parent_id master_id relationship_id worker_id tenant_id depth].each do |key|
              values[key] = options[key] if options.key?(key)
            end
            values
          end
        end
      end
    end
  end
end
