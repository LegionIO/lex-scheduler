# frozen_string_literal: true

require 'legion/extensions/scheduler/helpers/schedule'
require 'legion/extensions/scheduler/helpers/reconciliation'
require 'legion/extensions/scheduler/helpers/occurrence'
require 'legion/transport'
require 'legion/transport/messages/dynamic'
require 'legion/transport/messages/subtask'
require 'legion/extensions/scheduler/transport/messages/refresh'

module Legion
  module Extensions
    module Scheduler
      module Runners
        module Schedule
          extend self # -- Client includes these public runner methods.

          include Legion::Extensions::Scheduler::Helpers::Schedule
          include Legion::Extensions::Scheduler::Helpers::Reconciliation
          include Legion::Extensions::Scheduler::Helpers::Occurrence

          # The standalone Client has no host dependency. A daemon supplies its
          # canonical DSL before loading runners; no substitute DSL is installed.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :reconcile_schedule,
                       desc: 'Validate or revise a schedule without replacing its identity or history',
                       remote_invocable: false, mcp_exposed: false,
                       inputs: {
                         schedule_id: { type: :integer, required: true, nullable: true }, definition: { type: :object, required: true },
                         expected_revision: { type: :integer, required: true, nullable: true },
                         activate: { type: :boolean, default: false }, dry_run: { type: :boolean, default: true }
                       },
                       outputs: {
                         success: { type: :boolean }, changed: { type: :boolean }, dry_run: { type: :boolean },
                         schedule_id: { type: :integer }, current_revision: { type: :integer }, proposed_revision: { type: :integer },
                         definition: { type: :object }, definition_version: { type: :integer }, active: { type: :boolean }, reason: { type: :symbol }
                       }
          end

          def reconcile_schedule(schedule_id:, definition:, expected_revision:, activate: false, dry_run: true, **)
            schedule_reconciliation_input!(schedule_id: schedule_id, definition: definition, expected_revision: expected_revision,
                                           activate: activate, dry_run: dry_run)
            proposed = schedule_reconciliation_definition(definition: definition)
            prior = models_class::Schedule[schedule_id]&.values&.dup unless schedule_id.nil?
            if schedule_reconciliation_conflict?(prior: prior, proposed: proposed, schedule_id: schedule_id, expected_revision: expected_revision)
              { success: false, changed: false, reason: :revision_conflict }
            elsif dry_run
              schedule_preview_definition(prior: prior, proposed: proposed, activate: activate)
            else
              schedule_apply_definition(prior: prior, proposed: proposed, activate: activate)
            end
          rescue Sequel::SerializationFailure => e
            handle_exception(e, level: :warn, operation: :reconcile_schedule, schedule_id: schedule_id)
            schedule_revision_conflict
          end

          def push_refresh(**)
            Legion::Extensions::Scheduler::Transport::Messages::Refresh.new.publish
          end

          # Compatibility for queued 0.3 refreshes. The singleton actor controls polling.
          def refresh(**); end

          def schedule_tasks(now: Time.now, **)
            result = { success: true, recorded: 0, skipped: 0, errors: [] }
            raise ArgumentError, 'scheduler and task storage must share a database' unless models_class::Schedule.db.equal?(data_connection)

            # A zone-less SQLite timestamp is parsed as local wall time. Keep
            # the same instant when a caller supplies a UTC or offset clock.
            now = now.getlocal if now.is_a?(Time) && data_connection.database_type == :sqlite && data_connection.timezone.nil?
            models_class::Schedule.all.each do |row|
              schedule_record_due(schedule: row.values, result: result, now: now)
            rescue Legion::Extensions::Scheduler::InvalidSchedule, Legion::JSON::ParseError, Sequel::Error,
                   Legion::Transport::PublishRejected, Legion::Transport::PayloadTooLarge, Legion::Transport::EncryptionNotReady,
                   Legion::Transport::TenantQuota::QuotaExceededError => e
              handle_exception(e, level: :error, operation: :schedule_tasks, schedule_id: row[:id])
              result[:success] = false
              result[:errors] << { schedule_id: row[:id], error: e.message[0, 256] }
            end
            result
          end

          def send_task(function_id:, args: {}, context: {}, transformation: nil, expiration: nil, idempotency_key: nil, **opts)
            metadata = Legion::Transport::Task::Protocol::METADATA_FIELDS
            raise ArgumentError, 'args must be a Hash' unless args.is_a?(Hash)
            raise ArgumentError, 'context must be a Hash' unless context.is_a?(Hash)
            if scheduled_origin?(fields: context) || scheduled_origin?(fields: opts)
              return { success: false, status: task_status(name: :blocked), reason: :scheduled_origin_required }
            end

            raise ArgumentError, 'idempotency_key must not be empty' if !idempotency_key.nil? && idempotency_key.to_s.strip.empty?

            args = opts.except(*metadata, *Legion::Transport::Message::ENVELOPE_KEYS) if args.empty?
            options = schedule_envelope(function_id: function_id, args: args, context: opts.slice(*metadata).merge(context),
                                        transformation: transformation, expiration: expiration)
            submission = schedule_submission(options: options, idempotency_key: idempotency_key)
            schedule_publish(task: submission[:task], options: options) if submission[:created]
            { success: true, created: submission[:created], task: submission[:task].values,
              status: Legion::Extensions::Scheduler::OCCURRENCE_STATUSES.fetch(:recorded) }
          end

          private

          def schedule_submission(options:, idempotency_key:)
            values = schedule_task_values(options: options)
            return { task: Legion::Data::Model::Task.create(values), created: true } if idempotency_key.nil?

            function_id = options[:function_id]
            key = Legion::Data::Model::Task.idempotency_key_for({ scheduler: idempotency_key, function_id: function_id })
            transaction_options = data_connection.database_type == :sqlite ? { mode: :immediate } : {}
            data_connection.transaction(**transaction_options) do
              Legion::Data::Model::Function.where(id: function_id).for_update.first
              existing = Legion::Data::Model::Task.first(idempotency_key: key)
              next { task: existing, created: false } if existing

              { task: Legion::Data::Model::Task.create(values.merge(idempotency_key: key)), created: true }
            end
          end

          def schedule_publish(task:, options:, occurrence: nil)
            chain_id = options[:chain_id] || schedule_json_hash(value: task[:payload], field: :payload)[:chain_id]
            if chain_id && !schedule_reserve_source(task: task, options: options, occurrence: occurrence)
              return { accepted: false, status: :scheduled_origin_required }
            end

            message = options.key?(:transformation) ? Legion::Transport::Messages::SubTask : Legion::Transport::Messages::Dynamic
            message.new(**options, task_id: task[:id]).publish!
          rescue Legion::Transport::PublishRejected => e
            schedule_release(task: task, occurrence: occurrence) if !options[:chain_id] && %i[unroutable nacked].include?(e.result[:status])
            raise
          rescue Legion::Transport::PayloadTooLarge, Legion::Transport::EncryptionNotReady, Legion::Transport::TenantQuota::QuotaExceededError => e
            schedule_release(task: task, occurrence: occurrence) unless options[:chain_id]
            raise e
          end

          # Legacy submissions alone can release a definitely rejected slot.
          def schedule_release(task:, occurrence:)
            data_connection.transaction do
              task.update(status: task_status(name: :failed), idempotency_key: nil)
              occurrence&.delete
            end
          end
        end
      end
    end
  end
end
