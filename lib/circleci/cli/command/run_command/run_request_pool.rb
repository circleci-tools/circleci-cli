# frozen_string_literal: true

module CircleCI
  module CLI
    module Command
      class RunRequestPool
        LIMIT = 4
        class RequestCanceled < StandardError; end
        private_constant :RequestCanceled

        def self.each_ordered(items, fetch_item, &)
          items.each_slice(LIMIT) { |batch| each_batch(batch, fetch_item, &) }
        end

        def self.fetch(items, &fetch_item)
          pending = Queue.new(items.each_with_index).tap(&:close)
          results = Array.new(items.size)
          workers = Array.new([items.size, LIMIT].min) do
            Thread.new { fetch_pending(pending, results, &fetch_item) }
          end
          workers.each(&:join)
          results.each { |result| raise result if result.is_a?(StandardError) }
          results
        end

        def self.each_batch(batch, fetch_item)
          workers = []
          batch.each_with_object(workers) { |item, started| started << Thread.new { fetch_one(item, fetch_item) } }
          workers.each { |worker| yield worker.value }
        ensure
          cancel_workers(workers)
        end

        def self.cancel_workers(workers)
          workers.each do |worker|
            worker.report_on_exception = false
            worker.raise(RequestCanceled)
          end
          workers.each(&method(:join_canceled_worker))
        end

        def self.join_canceled_worker(worker)
          worker.join
        rescue RequestCanceled
          nil
        end

        def self.fetch_one(item, fetch_item)
          # Deliver cancellation in the request, leaving session setup and cleanup uninterrupted.
          Thread.handle_interrupt(RequestCanceled => :never) do
            Networking::HTTPClient::Session.open(max_retries: 1) do |session|
              Thread.handle_interrupt(RequestCanceled => :immediate) { fetch_item.call(session, item) }
            end
          end
        rescue StandardError => e
          e
        end

        def self.fetch_pending(pending, results)
          Networking::HTTPClient::Session.open(max_retries: 1) do |session|
            while (entry = pending.pop)
              item, index = entry
              results[index] = yield(session, item)
            end
          rescue StandardError => e
            pending.clear
            results[index] = e
          end
        end

        private_class_method :each_batch, :cancel_workers, :join_canceled_worker, :fetch_one, :fetch_pending
      end
    end
  end
end
