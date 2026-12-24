# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Helpers
        module Occurrence
          private

          def schedule_record_due(schedule:, result:, now:)
            latest = schedule_reconcile(schedule: schedule, now: now)
            return unless schedule[:active]

            policy = schedule_policy(schedule: schedule)
            parsed = schedule_parse(schedule: schedule)
            times = schedule_due_times(schedule: schedule, parsed: parsed, policy: policy, latest: latest, now: now)
            return if times.empty? || schedule_blocked?(schedule: schedule, overlap: policy[:overlap], now: now)

            times.each do |scheduled_at|
              skip = policy[:misfire] == 'skip' && now - scheduled_at > settings[:misfire_grace_seconds]
              claim = schedule_claim(schedule: schedule, scheduled_at: scheduled_at, now: now, skip: skip)
              break unless claim

              schedule_publish_occurrence(**claim, now: now) unless skip
              result[skip ? :skipped : :recorded] += 1
              break if !skip && (policy[:overlap] == 'forbid' || policy[:basis] == 'completed')

              schedule = schedule.merge(lock_version: schedule[:lock_version] + 1)
            rescue Legion::Transport::PublishRejected => e
              raise unless claim && e.result[:status] == :confirm_timeout

              # A consumer may already have received the message. Report only
              # the stored identifiers and leave the original claim intact.
              ids = { schedule_id: schedule[:id], occurrence_id: claim.fetch(:occurrence).id, task_id: claim.fetch(:task).id }
              message = "confirm_timeout delivery=unknown schedule_id=#{ids[:schedule_id]} occurrence_id=#{ids[:occurrence_id]} task_id=#{ids[:task_id]}"
              handle_exception(e.exception(message), level: :error, operation: :schedule_tasks, **ids)
              result[:success] = false
              result[:errors] << ids.merge(error: message)
              break
            end
          end

          def schedule_blocked?(schedule:, overlap:, now:)
            pending = models_class::ScheduleOccurrence.where(schedule_id: schedule[:id], completed_at: nil).exclude(task_id: nil)
            return pending.any? if overlap == 'forbid'
            return pending.where(delivered_at: nil).any? if overlap == 'allow'

            slots = pending.limit(2).all
            return false if slots.empty?
            return true unless slots.one?

            !stale_queue_slot?(schedule: schedule, slot: slots.first, now: now)
          end

          # A broker receipt proves publication only. Never resend or settle
          # an earlier task. Permit one fresh slot on opted-in pollers.
          def stale_queue_slot?(schedule:, slot:, now:)
            return false unless slot[:status] == Legion::Extensions::Scheduler::OCCURRENCE_STATUSES.fetch(:delivered)
            return false unless slot[:delivered_at] && slot[:delivered_at].to_time <= now - settings.fetch(:stale_queue_after_seconds)

            task = stale_poll_task(slot: slot)
            return false unless task && task[:status] == task_status(name: :queued)
            return false unless task.values.values_at(:updated, :cancelled_at, :results, :parent_id, :master_id, :relationship_id, :worker_id,
                                                      :task_delay, :idempotency_key, :attempt_id, :execution_token, :completed_at).all?(&:nil?)

            packet = schedule_json_hash(value: task[:payload], field: :payload)
            return false unless original_poll?(schedule: schedule, slot: slot, task: task, packet: packet)
            return false unless packet[:definition_version] == schedule[:definition_version]
            return false if packet.key?(:overlap_policy) && packet[:overlap_policy] != schedule[:overlap_policy]

            expected = schedule_envelope(function_id: schedule[:function_id], transformation: schedule[:transformation],
                                         expiration: schedule[:task_ttl], **schedule_inputs(schedule: schedule))
            packet.except(:schedule_id, :occurrence_id, :definition_version, :overlap_policy) == expected
          end

          # During the claim, defer a busy task to the next poll. A worker
          # changing it must finish before we can rely on its queued status.
          def stale_poll_task(slot:)
            return slot.task unless data_connection.in_transaction?

            rows = Legion::Data::Model::Task.where(id: slot[:task_id])
            return rows.for_no_key_update.skip_locked.first if rows.db.database_type == :postgres && rows.supports_skip_locked?

            rows.for_update.first
          end

          # The original delivery may predate opt-in. Its saved position must
          # still identify this occurrence, even after a later cadence edit.
          def original_poll?(schedule:, slot:, task:, packet:)
            version = packet[:definition_version]
            return false unless version.is_a?(Integer) && version.positive?
            return false unless slot[:occurrence_key] == "schedule:#{schedule[:id]}:#{version}:#{slot[:scheduled_at].to_time.getutc.iso8601(6)}"
            return false unless packet.values_at(:schedule_id, :occurrence_id, :function_id) == [schedule[:id], slot[:id], task[:function_id]]
            return false unless task[:function_id] == schedule[:function_id]

            scope = %i[tenant_id parent_id master_id relationship_id]
            return false unless task.values.values_at(*scope) == packet.values_at(*scope)

            packet[:args].is_a?(Hash) && task[:function_args] == json_dump(packet[:args]) &&
              task[:tenant_id] == schedule_inputs(schedule: schedule)[:context][:tenant_id]
          end

          # Commit the version check and unique slot before sending so consumers
          # see the task and no database connection waits on the broker.
          def schedule_claim(schedule:, scheduled_at:, now:, skip:)
            key = "#{schedule_key_prefix(schedule: schedule)}#{scheduled_at.getutc.iso8601(6)}"
            data_connection.transaction do
              claim = models_class::Schedule.where(id: schedule[:id], active: true, lock_version: schedule[:lock_version],
                                                   definition_version: schedule[:definition_version])
              if schedule[:overlap_policy] == 'allow_one_stale'
                claim = claim.where(schedule.slice(:function_id, :payload, :context, :transformation, :task_ttl, :overlap_policy, :interval_basis,
                                                   :misfire_policy))
              end
              changed = claim.update(lock_version: schedule[:lock_version] + 1)
              next if changed.zero? || models_class::ScheduleOccurrence.first(occurrence_key: key)
              # A late consumer may have started between the initial poll
              # and this claim. Recheck before recording the new slot.
              next if schedule[:overlap_policy] == 'allow_one_stale' && schedule_blocked?(schedule: schedule, overlap: schedule[:overlap_policy], now: now)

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
              task = Legion::Data::Model::Task.create(schedule_task_values(options: options, overlap_policy: schedule[:overlap_policy]))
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

          def schedule_reconcile(schedule:, now:)
            occurrences = models_class::ScheduleOccurrence.where(schedule_id: schedule[:id])
            occurrences.where(completed_at: nil).exclude(task_id: nil).all.each do |occurrence|
              task = occurrence.task
              outcome = schedule_task_outcome(task: task, depth: 0, now: now)
              next unless outcome && (outcome[:completed_at] || outcome[:status] != occurrence[:status])

              receipt = occurrences.where(occurrence.values.slice(:id, :task_id, :occurrence_key, :scheduled_at, :status, :completed_at))
              if schedule[:overlap_policy] == 'allow_one_stale'
                packet = schedule_json_hash(value: task[:payload], field: :payload)
                next unless original_poll?(schedule: schedule, slot: occurrence, task: task, packet: packet)

                identity = task.values.slice(:id, :function_id, :tenant_id, :function_args, :payload, :status, :cancelled_at, :parent_id, :master_id,
                                             :relationship_id, :attempt_id, :execution_token)
                receipt = receipt.where(Legion::Data::Model::Task.where(identity).exists)
              end
              data_connection.transaction do
                changed = receipt.update(outcome.slice(:completed_at, :status))
                next if changed.zero?

                # Recovery after interruption can prove completion without a broker receipt.
                schedule_advance_cursor(occurrence: occurrence, now: now) if outcome[:completed_at] && !occurrence[:delivered_at]
                models_class::ScheduleLog.create(schedule_id: schedule[:id], task_id: occurrence[:task_id], success: outcome[:success],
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
