# frozen_string_literal: true

require 'legion/extensions/scheduler'
require 'legion/transport'

module Legion
  module Extensions
    module Scheduler
      module Transport
        module Messages
          class Refresh < Legion::Transport::Message
            include Legion::Settings::Helper

            def exchange
              Legion::Transport::Exchange
            end

            def publish_exchange_name
              'lex.scheduler'
            end

            def routing_key
              'schedule'
            end

            def expiration
              settings[:schedule_queue][:message_ttl_ms]
            end

            def message
              { function: 'refresh', runner_class: 'Legion::Extensions::Scheduler::Runners::Schedule' }
            end
          end
        end
      end
    end
  end
end
