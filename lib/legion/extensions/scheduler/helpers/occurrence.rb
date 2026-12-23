# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Helpers
        module Occurrence
          private

          def schedule_record_due(schedule:, result:, now:)
            latest = schedule_reconcile(schedule_id: schedule[:id], now: now)
            return unless schedule[:active]

            policy = schedule_policy(schedule: schedule)
            parsed = schedule_parse(schedule: schedule)
            pending = models_class::ScheduleOccurrence.where(schedule_id: schedule[:id], completed_at: nil).exclude(task_id: nil)
            return if (policy[:overlap] == 'forbid' ? pending : pending.where(delivered_at: nil)).any?

            times = schedule_due_times(schedule: schedule, parsed: parsed, policy: policy, latest: latest, now: now)
            times.each do |scheduled_at|
              skip = policy[:misfire] == 'skip' && now - scheduled_at > settings[:misfire_grace_seconds]
              claim = schedule_claim(schedule: schedule, scheduled_at: scheduled_at, now: now, skip: skip)
              break unless claim

              schedule_publish_occurrence(**claim, now: now) unless skip
              result[skip ? :skipped : :recorded] += 1
              break if !skip && (policy[:overlap] == 'forbid' || policy[:basis] == 'completed')

              schedule = schedule.merge(lock_version: schedule[:lock_version] + 1)
            end
          end

          # Commit the version check and unique slot before sending so consumers
          # see the task and no database connection waits on the broker.
          def schedule_claim(schedule:, scheduled_at:, now:, skip:)
            key = "#{schedule_key_prefix(schedule: schedule)}#{scheduled_at.getutc.iso8601(6)}"
            data_connection.transaction do
              claim = models_class::Schedule.where(id: schedule[:id], active: true, lock_version: schedule[:lock_version],
                                                   definition_version: schedule[:definition_version])
              changed = claim.update(lock_version: schedule[:lock_version] + 1)
              next if changed.zero? || models_class::ScheduleOccurrence.first(occurrence_key: key)

              occurrence = models_class::ScheduleOccurrence.create(
                schedule_id: schedule[:id], occurrence_key: key, scheduled_at: scheduled_at, recorded_at: now,
                status: Legion::Extensions::Scheduler::OCCURRENCE_STATUSES.fetch(skip ? :skipped : :recorded)
              )
              if skip
                models_class::Schedule.where(id: schedule[:id]).update(last_run: scheduled_at, updated: now)
                next { occurrence: occurrence }
              end

              options = schedule_envelope(function_id: schedule[:function_id], transformation: schedule[:transformation],
                                          expiration: schedule[:task_ttl], **schedule_inputs(schedule: schedule))
              options.merge!(schedule_id: schedule[:id], occurrence_id: occurrence[:id], definition_version: schedule[:definition_version])
              task = Legion::Data::Model::Task.create(schedule_task_values(options: options))
              occurrence.update(task_id: task[:id])
              { occurrence: occurrence, options: options, task: task }
            end
          end

          def schedule_publish_occurrence(occurrence:, options:, task:, now:)
            schedule_publish(task: task, options: options, occurrence: occurrence)
            data_connection.transaction do
              # A fast consumer can finish before the publisher receives confirmation.
              statuses = Legion::Extensions::Scheduler::OCCURRENCE_STATUSES
              slot = models_class::ScheduleOccurrence.where(id: occurrence[:id])
              changed = slot.where(status: statuses.fetch(:recorded)).update(delivered_at: now, status: statuses.fetch(:delivered))
              slot.update(delivered_at: now) if changed.zero?
              models_class::ScheduleLog.create(schedule_id: occurrence[:schedule_id], task_id: task[:id], function_id: task[:function_id],
                                               success: nil, status: 'dispatched', created: now)
              schedule_advance_cursor(occurrence: occurrence, now: now)
            end
          end

          def schedule_advance_cursor(occurrence:, now:)
            slot = occurrence[:scheduled_at]
            models_class::Schedule.where(id: occurrence[:schedule_id])
                                  .where { (last_run =~ nil) | (last_run < slot) }
                                  .update(last_run: slot, updated: now)
          end

          def schedule_reconcile(schedule_id:, now:)
            occurrences = models_class::ScheduleOccurrence.where(schedule_id: schedule_id)
            occurrences.where(completed_at: nil).exclude(task_id: nil).all.each do |occurrence|
              outcome = schedule_task_outcome(task: occurrence.task, depth: 0, now: now)
              next unless outcome && (outcome[:completed_at] || outcome[:status] != occurrence[:status])

              data_connection.transaction do
                changed = occurrences.where(id: occurrence[:id], status: occurrence[:status], completed_at: nil)
                                     .update(outcome.slice(:completed_at, :status))
                next if changed.zero?

                # Recovery after interruption can prove completion without a broker receipt.
                schedule_advance_cursor(occurrence: occurrence, now: now) if outcome[:completed_at] && !occurrence[:delivered_at]
                models_class::ScheduleLog.create(schedule_id: schedule_id, task_id: occurrence[:task_id], success: outcome[:success],
                                                 status: outcome[:status], created: outcome[:completed_at] || now)
              end
            end
            # Replacing a one-shot may place the new expression before a prior slot.
            occurrences.reverse_order(:id).first
          end

          def schedule_task_outcome(task:, depth:, now:)
            if depth > settings[:execution][:max_depth]
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'task fanout ancestry exceeds configured maximum depth'
            end
            return unless task && task_terminal_status?(status: task[:status])
            return { completed_at: nil, status: task[:status], success: false } if task[:status] == task_status(name: :unknown)

            completed_at = task[:completed_at] || task[:updated] || now
            if [task_status(name: :multiplied), 'multiplied'].include?(task[:status])
              return schedule_fanout_outcome(task: task, depth: depth, now: now, completed_at: completed_at)
            end

            { completed_at: completed_at, status: task[:status], success: [task_status(name: :completed), 'complete', 'completed'].include?(task[:status]) }
          end

          def schedule_fanout_outcome(task:, depth:, now:, completed_at:)
            outcomes = task.children.map { |child| schedule_task_outcome(task: child, depth: depth + 1, now: now) }
            return if outcomes.any?(&:nil?)
            return { completed_at: nil, status: task_status(name: :unknown), success: false } if outcomes.any? { |outcome| outcome[:completed_at].nil? }

            status = schedule_fanout_status(outcomes: outcomes)
            { completed_at: ([completed_at] + outcomes.map { |outcome| outcome[:completed_at] }).max,
              success: status == :completed, status: task_status(name: status) }
          end

          def schedule_fanout_status(outcomes:)
            statuses = outcomes.filter_map { |outcome| outcome[:status] unless outcome[:success] }
            return :completed if statuses.empty?

            cancelled = [task_status(name: :cancelled), 'cancelled', 'canceled']
            skipped = [task_status(name: :skipped), 'skipped']
            return :failed unless (statuses - cancelled - skipped).empty?

            statuses.intersect?(cancelled) ? :cancelled : :skipped
          end
        end
      end
    end
  end
end
