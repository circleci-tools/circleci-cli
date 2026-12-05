# frozen_string_literal: true

require 'circleci/cli/command/ordered_worker_pool'

module CircleCI
  module CLI
    module Command
      class RunRequestPool
        def self.each_ordered(items, fetch_item, &)
          OrderedWorkerPool.each_ordered(items, fetch_item, with_worker: method(:open_session), &)
        end

        def self.fetch(items, raise_errors: true, &)
          OrderedWorkerPool.fetch(items, raise_errors:, with_worker: method(:open_session), &)
        end

        def self.open_session(&)
          Networking::HTTPClient::Session.open(max_retries: 1, &)
        end
        private_class_method :open_session
      end
    end
  end
end
