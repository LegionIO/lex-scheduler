# frozen_string_literal: true

require 'legion/extensions/transport'
require 'legion/extensions/scheduler'

module Legion
  module Extensions
    module Scheduler
      module Transport
        extend Legion::Extensions::Transport

        def self.e_to_q
          [
            { to: 'schedule', routing_key: "#{amqp_prefix}.runners.schedule.#" },
            { to: 'schedule', routing_key: 'schedule' }
          ]
        end
      end
    end
  end
end
