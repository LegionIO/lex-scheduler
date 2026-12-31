# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Helpers
        # Bounded re-publication of stalled TechnicalEvents.collect polls.
        #
        # Only allow_one_stale schedules targeting the recognized collector
        # function are eligible.  Each original task is admitted at most once
        # through a unique database constraint.  Unknown publication outcomes
        # are preserved as unknown; crash before or after the broker send has
        # a durable bounded next action via the admission record.
        #
        # Physical GET attempts are distinguished from committed feed events:
        # re-publication may cause multiple GitHub reads, but the feed model's
        # generation-based optimistic claim prevents duplicate logical commits.
        module CollectorRecovery
          COLLECTOR_NAMESPACE = 'Legion::Extensions::Github::Runners::TechnicalEvents'
          COLLECTOR_FUNCTION = 'collect'

          private

          # ── entry point (called from schedule_tasks) ───────────────────────

          def schedule_recover_collectors(result:, now:)
            return unless collector_recovery_available?

            batch = collector_recovery_settings

            # Phase 1: resolve admissions left incomplete by prior crashes.
            resumed = collector_resolve_incomplete(batch: batch, now: now, result: result)
            remaining = batch[:batch_size] - resumed.size
            return unless remaining.positive?

            # Phase 2: admit and re-publish newly detected stalled polls.
            collector_stalled_polls(batch: batch.merge(batch_size: remaining), now: now).each do |row|
              collector_recover_poll(row: row, result: result, now: now)
            rescue Sequel::UniqueConstraintViolation => e
              # Another tick admitted this task concurrently.
              handle_exception(e, level: :warn, operation: :collector_recovery_duplicate, task_id: row[:id])
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :collector_recovery, task_id: row[:id])
              result[:errors] << { task_id: row[:id], error: e.message, recovery: true }
            end
          end

          # ── guards ─────────────────────────────────────────────────────────

          def collector_recovery_available?
            return false unless defined?(Legion::Extensions::Github::Runners::TechnicalEvents)

            # The GitHub extension's tracked/enabled technical_events policy is required.
            github_policy = Legion::Settings.dig(:extensions, :github, :technical_events)
            return false unless github_policy.is_a?(Hash) && github_policy[:enabled] == true

            policy = settings[:collector_recovery]
            policy.is_a?(Hash) && policy[:enabled] == true
          end

          def collector_recovery_settings
            policy = settings.fetch(:collector_recovery)
            %i[grace_seconds max_age_seconds batch_size].each do |key|
              value = policy.fetch(key)
              raise ArgumentError, "collector_recovery.#{key} must be a positive integer" unless value.is_a?(Integer) && value.positive?
            end
            raise ArgumentError, 'collector recovery window must exceed grace' unless policy[:max_age_seconds] > policy[:grace_seconds]

            policy
          end

          # ── Phase 1: stale admission resolution ────────────────────────────

          def collector_resolve_incomplete(batch:, now:, result:)
            model = models_class::ScheduleCollectorRecovery
            cutoff = now - batch[:grace_seconds]

            # Crashed during publication: outcome unknown — preserve honestly.
            model.where(status: 'publishing').where(Sequel.lit('publication_started_at <= ?', cutoff))
                 .update(status: 'unknown')

            # Crashed before publication: full reauthentication then bounded retry.
            model.where(status: 'admitted').where(Sequel.lit('admitted_at <= ?', cutoff))
                 .order(:task_id).limit(batch[:batch_size]).all.each do |admission|
              envelope = json_load(admission[:envelope])
              authenticated = collector_authenticate_for_send(
                task_id: admission[:task_id], schedule_id: admission[:schedule_id],
                occurrence_id: admission[:occurrence_id], envelope: envelope
              )
              unless authenticated
                model.where(id: admission[:id], status: 'admitted')
                     .update(status: 'failed', publication_result: json_dump({ error: 'reauthentication_failed' }))
                next
              end
              publication = collector_attempt_publication(admission: admission.values, envelope: envelope,
                                                          task_id: admission[:task_id], now: now)
              result[:recovery_publications] = result.fetch(:recovery_publications, 0) + 1 if publication == :published
              result[:recovery_unknown] = result.fetch(:recovery_unknown, 0) + 1 if publication == :unknown
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :collector_recovery_stale,
                               task_id: admission[:task_id])
            end
          end

          # ── Phase 2: new stalled poll detection ────────────────────────────

          def collector_stalled_polls(batch:, now:)
            task_t     = Sequel[:tasks]
            slot_t     = Sequel[:schedule_occurrences]
            sched_t    = Sequel[:schedules]
            func_t     = Sequel[:functions]
            runner_t   = Sequel[:runners]
            recovery_t = Sequel[:schedule_collector_recoveries]

            since  = now - batch[:max_age_seconds]
            cutoff = now - batch[:grace_seconds]

            Legion::Data::Model::Task
              .join(:schedule_occurrences, task_id: task_t[:id])
              .join(:schedules, id: slot_t[:schedule_id])
              .join(:functions, id: sched_t[:function_id])
              .join(:runners, id: func_t[:runner_id])
              .left_join(:schedule_collector_recoveries, task_id: task_t[:id])
              .where(runner_t[:namespace]     => COLLECTOR_NAMESPACE,
                     func_t[:name]            => COLLECTOR_FUNCTION,
                     sched_t[:overlap_policy] => 'allow_one_stale',
                     sched_t[:active]         => true,
                     task_t[:status]          => task_status(name: :queued),
                     task_t[:cancelled_at]    => nil,
                     task_t[:parent_id]       => nil,
                     slot_t[:completed_at]    => nil,
                     recovery_t[:id]          => nil)
              .where(task_t[:created] >= since)
              .where(slot_t[:recorded_at] <= cutoff)
              .select_all(:tasks)
              .select_append(
                slot_t[:id].as(:slot_id), slot_t[:schedule_id].as(:slot_schedule_id),
                slot_t[:occurrence_key].as(:slot_occurrence_key),
                slot_t[:scheduled_at].as(:slot_scheduled_at),
                slot_t[:recorded_at].as(:slot_recorded_at),
                slot_t[:delivered_at].as(:slot_delivered_at),
                slot_t[:status].as(:slot_status),
                sched_t[:definition_version].as(:schedule_version)
              )
              .order(task_t[:id])
              .limit(batch[:batch_size])
              .all
          end

          def collector_recover_poll(row:, result:, now:)
            task = row.values
            envelope_raw = task[:payload]
            return unless envelope_raw.is_a?(String) && !envelope_raw.strip.empty?

            envelope = json_load(envelope_raw)
            return unless envelope.is_a?(Hash) && envelope[:function] == COLLECTOR_FUNCTION

            # Full authentication: envelope ↔ schedule ↔ occurrence ↔ canonical route.
            return unless collector_authenticate_envelope(task_model: row, task: task, envelope: envelope)

            reply_mode = collector_detect_reply_mode(task: task)

            admission = collector_create_admission(
              task: task, envelope_raw: envelope_raw, reply_mode: reply_mode, now: now
            )
            return unless admission

            publication = collector_attempt_publication(admission: admission, envelope: envelope, task_id: task[:id], now: now)
            result[:recovery_publications] = result.fetch(:recovery_publications, 0) + 1 if publication == :published
            result[:recovery_unknown] = result.fetch(:recovery_unknown, 0) + 1 if publication == :unknown
          end

          # ── authentication ─────────────────────────────────────────────────

          # Authenticate a scan-detected poll before admission.
          # `task_model` is the Sequel::Model instance (needed by original_poll?).
          def collector_authenticate_envelope(task_model:, task:, envelope:)
            return false unless collector_untouched_task?(task: task)
            return false unless envelope[:definition_version] == task[:schedule_version]
            return false unless envelope[:schedule_id] == task[:slot_schedule_id]
            return false unless envelope[:occurrence_id] == task[:slot_id]

            schedule = models_class::Schedule.where(id: task[:slot_schedule_id], active: true,
                                                    overlap_policy: 'allow_one_stale').first
            return false unless schedule
            return false unless schedule[:definition_version] == envelope[:definition_version]
            return false unless schedule[:function_id] == envelope[:function_id]

            occurrence = models_class::ScheduleOccurrence.where(id:           task[:slot_id],
                                                                schedule_id:  schedule[:id],
                                                                completed_at: nil).first
            return false unless occurrence && occurrence[:task_id] == task[:id]

            packet = envelope.except(:overlap_policy)
            return false unless original_poll?(schedule: schedule.values, slot: occurrence,
                                               task: task_model, packet: packet)

            collector_verify_canonical_route(schedule: schedule.values, envelope: packet)
          rescue Legion::Extensions::Scheduler::InvalidSchedule, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :authenticate_collector_recovery, task_id: task[:id])
            false
          end

          # Authenticate a stale admission before its first publication attempt.
          # Loads every participant fresh — no scan cache.
          def collector_authenticate_for_send(task_id:, schedule_id:, occurrence_id:, envelope:)
            task = Legion::Data::Model::Task.where(id: task_id, status: task_status(name: :queued),
                                                   cancelled_at: nil, parent_id: nil).first
            return false unless task && collector_untouched_task?(task: task.values)
            return false unless json_load(task[:payload]) == envelope

            schedule = models_class::Schedule.where(id: schedule_id, active: true,
                                                    overlap_policy: 'allow_one_stale').first
            return false unless schedule
            return false unless schedule[:definition_version] == envelope[:definition_version]
            return false unless schedule[:function_id] == envelope[:function_id]

            occurrence = models_class::ScheduleOccurrence.where(id:           occurrence_id,
                                                                schedule_id:  schedule_id,
                                                                completed_at: nil).first
            return false unless occurrence && occurrence[:task_id] == task_id

            packet = envelope.except(:overlap_policy)
            return false unless original_poll?(schedule: schedule.values, slot: occurrence,
                                               task: task, packet: packet)

            collector_verify_canonical_route(schedule: schedule.values, envelope: packet)
          rescue Legion::Extensions::Scheduler::InvalidSchedule, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :authenticate_collector_publication, task_id: task_id)
            false
          end

          # Reject envelopes whose routing diverges from what the current
          # registered function/extension would produce.
          def collector_verify_canonical_route(schedule:, envelope:)
            return false unless envelope[:runner_class] == COLLECTOR_NAMESPACE && envelope[:function] == COLLECTOR_FUNCTION
            return false if schedule[:transformation] || envelope.key?(:transformation)

            policy = Legion::Settings.dig(:extensions, :github, :technical_events)
            return false unless policy.is_a?(Hash) && policy[:enabled] == true
            return false unless Legion::Extensions::Github.technical_repositories(policy: policy).include?(envelope.dig(:args, :repository))

            expected = schedule_envelope(function_id:    schedule[:function_id],
                                         transformation: schedule[:transformation],
                                         expiration:     schedule[:task_ttl],
                                         **schedule_inputs(schedule: schedule))
            envelope.except(:schedule_id, :occurrence_id, :definition_version, :overlap_policy) == expected
          rescue Legion::Extensions::Scheduler::InvalidSchedule => e
            handle_exception(e, level: :warn, operation: :authenticate_collector_route, schedule_id: schedule[:id])
            false
          end

          def collector_untouched_task?(task:)
            task[:status] == task_status(name: :queued) &&
              task.values_at(:updated, :cancelled_at, :results, :parent_id, :master_id, :relationship_id, :worker_id,
                             :task_delay, :idempotency_key, :attempt_id, :execution_token, :completed_at).all?(&:nil?)
          end

          # ── admission & publication ────────────────────────────────────────

          def collector_create_admission(task:, envelope_raw:, reply_mode:, now:)
            tx_opts = data_connection.database_type == :sqlite ? { mode: :immediate } : {}
            data_connection.transaction(**tx_opts) do
              # Full identity re-verification under lock — reject a consumed/rewritten row.
              rows = Legion::Data::Model::Task.where(
                id: task[:id], status: task_status(name: :queued),
                cancelled_at: nil, parent_id: nil,
                function_id: task[:function_id], function_args: task[:function_args],
                payload: task[:payload], tenant_id: task[:tenant_id]
              )
              current = data_connection.database_type == :postgres ? rows.for_no_key_update.first : rows.for_update.first
              next unless current && collector_untouched_task?(task: current.values)

              # Schedule must still be active with matching policy and definition.
              sched_check = models_class::Schedule.where(
                id: task[:slot_schedule_id], active: true,
                overlap_policy: 'allow_one_stale',
                definition_version: task[:schedule_version],
                function_id: task[:function_id]
              ).first
              next unless sched_check
              next unless collector_authenticate_for_send(task_id: task[:id], schedule_id: task[:slot_schedule_id],
                                                          occurrence_id: task[:slot_id], envelope: json_load(envelope_raw))

              models_class::ScheduleCollectorRecovery.create(
                task_id: task[:id], schedule_id: task[:slot_schedule_id],
                occurrence_id: task[:slot_id],
                original_task: json_dump(task.slice(:id, :function_id, :function_args,
                                                    :tenant_id, :status)),
                original_occurrence: json_dump(task.slice(:slot_id, :slot_schedule_id,
                                                          :slot_occurrence_key, :slot_scheduled_at,
                                                          :slot_recorded_at, :slot_delivered_at,
                                                          :slot_status)),
                envelope: envelope_raw, status: 'admitted',
                reply_mode: reply_mode, admitted_at: now
              ).values
            end
          end

          def collector_attempt_publication(admission:, envelope:, task_id:, now:)
            model = models_class::ScheduleCollectorRecovery
            # CAS: exactly one row must transition.  Two resumed ticks seeing
            # the same stale admission race here; only the winner publishes.
            changed = model.where(id: admission[:id], status: 'admitted')
                           .update(status: 'publishing', publication_started_at: now)
            return unless changed == 1

            unless collector_authenticate_for_send(task_id: task_id, schedule_id: admission[:schedule_id],
                                                   occurrence_id: admission[:occurrence_id], envelope: envelope)
              model.where(id: admission[:id], status: 'publishing')
                   .update(status: 'failed', publication_result: json_dump({ error: 'reauthentication_failed' }))
              return
            end

            options = envelope.except(:overlap_policy)
            message_class = options.key?(:transformation) ? Legion::Transport::Messages::SubTask : Legion::Transport::Messages::Dynamic
            pub_result = message_class.new(**options, task_id: task_id).publish!

            model.where(id: admission[:id])
                 .update(status:             'published',
                         publication_result: json_dump(pub_result.slice(:accepted, :status)),
                         published_at:       now)
            :published
          rescue Legion::Transport::PublishRejected => e
            status = e.result[:status] == :confirm_timeout ? 'unknown' : 'failed'
            model.where(id: admission[:id])
                 .update(status:             status,
                         publication_result: json_dump(e.result.slice(:accepted, :status)),
                         published_at:       now)
            # Unknown: message may have been delivered — do not re-raise.
            # Failed: definite rejection, propagate so the caller can record it.
            raise unless status == 'unknown'

            handle_exception(e, level: :warn, operation: :publish_collector_recovery, task_id: task_id)
            :unknown
          rescue StandardError => e
            # Crash during send: outcome unknown, preserve honestly.
            model.where(id: admission[:id])
                 .update(status:             'unknown',
                         publication_result: json_dump({ error: e.class.name }))
            raise
          end

          # ── saved reply detection ──────────────────────────────────────────

          def collector_detect_reply_mode(task:)
            collector_saved_reply_for?(task: task) ? 'saved_reply' : 'republish'
          end

          def collector_saved_reply_for?(task:)
            return false unless defined?(Legion::Extensions::Github::Data::Model::GithubTechnicalFeed)

            args = task[:function_args]
            return false unless args.is_a?(String)

            parsed = json_load(args)
            return false unless parsed.is_a?(Hash) && parsed[:repository].is_a?(String)

            scope = { tenant_id: task[:tenant_id].to_s, repository: parsed[:repository] }
            feed = Legion::Extensions::Github::Data::Model::GithubTechnicalFeed.where(scope).first
            feed && feed[:pending_task_id] == task[:id]
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :collector_saved_reply_check,
                             task_id: task[:id])
            false
          end
        end
      end
    end
  end
end
