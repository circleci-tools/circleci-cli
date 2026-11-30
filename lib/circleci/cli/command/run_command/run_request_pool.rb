# frozen_string_literal: true

module CircleCI
  module CLI
    module Command
      class RunRequestPool
        LIMIT = 4
        class RequestCanceled < StandardError; end
        private_constant :RequestCanceled

        def self.each_ordered(items, fetch_item)
          workers = []
          items.each do |item|
            yield take_result(workers) if workers.size == LIMIT
            Thread.handle_interrupt(Exception => :never) { workers << Thread.new { fetch_one(item, fetch_item) } }
          end
          yield take_result(workers) until workers.empty?
        ensure
          cancel_workers(workers)
        end

        def self.fetch(items, &)
          pending = Queue.new(items.each_with_index).tap(&:close)
          results = Array.new(items.size)
          fetch_workers(pending, results, &)
          results.each { |result| raise result if result.is_a?(StandardError) }
          results
        end

        def self.take_result(workers)
          result = workers.first.value
          workers.shift
          result
        end

        def self.fetch_workers(pending, results, &)
          workers = []
          # Defer interrupts while registering workers and while shutting them down.
          Thread.handle_interrupt(Exception => :never) do
            [results.size, LIMIT].min.times do
              workers << Thread.new { run_fetch_worker(pending, results, &) }
            end
            Thread.handle_interrupt(Exception => :immediate) { workers.each(&:join) }
          ensure
            pending.clear
            cancel_workers(workers)
          end
        end

        def self.cancel_workers(workers)
          Thread.handle_interrupt(Exception => :never) do
            workers.each do |worker|
              worker.report_on_exception = false
              worker.raise(RequestCanceled)
            end
            errors = workers.filter_map(&method(:join_canceled_worker))
            raise errors.first unless errors.empty?
          end
        end

        def self.join_canceled_worker(worker)
          worker.join
          nil
        rescue RequestCanceled
          nil
        rescue Exception => e # rubocop:disable Lint/RescueException -- Join every worker before propagating an error.
          e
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

        def self.run_fetch_worker(pending, results, &)
          Thread.handle_interrupt(Exception => :immediate, RequestCanceled => :never) do
            fetch_pending(pending, results, &)
          end
        rescue RequestCanceled
          nil
        end

        def self.fetch_pending(pending, results)
          Networking::HTTPClient::Session.open(max_retries: 1) do |session|
            while (entry = pending.pop)
              item, index = entry
              results[index] = Thread.handle_interrupt(RequestCanceled => :immediate) { yield(session, item) }
            end
          rescue StandardError => e
            raise if e.is_a?(RequestCanceled)

            pending.clear
            results[index] = e
          end
        end

        private_class_method :take_result, :fetch_workers, :cancel_workers, :join_canceled_worker, :fetch_one,
                             :run_fetch_worker, :fetch_pending
      end
    end
  end
end
