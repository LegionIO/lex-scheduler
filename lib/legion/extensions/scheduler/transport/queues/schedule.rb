# frozen_string_literal: true

require 'legion/extensions/scheduler'
require 'legion/transport'

module Legion
  module Extensions
    module Scheduler
      module Transport
        module Queues
          class Schedule < Legion::Transport::Queue
            include Legion::Settings::Helper

            def queue_options
              {
                arguments:   {
                  'x-single-active-consumer': settings[:schedule_queue][:single_active_consumer],
                  'x-message-ttl':            settings[:schedule_queue][:message_ttl_ms]
                },
                auto_delete: false
              }
            end
          end
        end
      end
    end
  end
end
