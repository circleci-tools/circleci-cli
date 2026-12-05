# frozen_string_literal: true

module CircleCI
  module CLI
    module Command
      class OrderedWorkerPool
        LIMIT = 4
        PASS_THROUGH = ->(&work) { work.call }
        class RequestCanceled < StandardError; end
        private_constant :PASS_THROUGH, :RequestCanceled

        def self.each_ordered(items, fetch_item, with_worker: PASS_THROUGH)
          with_workers do |workers|
            Thread.handle_interrupt(Exception => :immediate) do
              items.each do |item|
                yield take_result(workers) if workers.size == LIMIT
                start_ordered_worker(workers, item, fetch_item, with_worker)
              end
              yield take_result(workers) until workers.empty?
            end
          end
        end

        def self.fetch(items, raise_errors: true, with_worker: PASS_THROUGH, &fetch_item)
          pending = Queue.new(items.each_with_index).tap(&:close)
          results = Array.new(items.size)
          fetch_workers(pending, results.size) do
            run_worker(with_worker) do |*context|
              fetch_pending(pending, results, raise_errors:) { |item| fetch_item.call(*context, item) }
            end
          end
          results.each { |result| raise result if result.is_a?(StandardError) } if raise_errors
          results
        end

        def self.with_workers
          workers = []
          Thread.handle_interrupt(Exception => :never) do
            yield workers
          ensure
            cancel_workers(workers)
          end
        end

        def self.start_ordered_worker(workers, item, fetch_item, with_worker)
          Thread.handle_interrupt(Exception => :never) do
            workers << Thread.new { fetch_one(item, fetch_item, with_worker) }
          end
        end

        def self.take_result(workers)
          result = workers.first.value
          workers.shift
          result
        end

        def self.fetch_workers(pending, size, &work)
          with_workers do |workers|
            [size, LIMIT].min.times { workers << Thread.new(&work) }
            Thread.handle_interrupt(Exception => :immediate) { workers.each(&:join) }
          ensure
            pending.clear
          end
        end

        def self.cancel_workers(workers)
          workers.each do |worker|
            worker.report_on_exception = false
            worker.raise(RequestCanceled)
          end
          errors = workers.filter_map(&method(:join_canceled_worker))
          raise errors.first unless errors.empty?
        end

        def self.join_canceled_worker(worker)
          worker.join
          nil
        rescue RequestCanceled
          nil
        rescue Exception => e # rubocop:disable Lint/RescueException -- Join every worker before propagating an error.
          e
        end

        def self.run_worker(with_worker, &)
          # Deliver cancellation during the request, leaving setup and cleanup uninterrupted.
          Thread.handle_interrupt(Exception => :immediate, RequestCanceled => :never) { with_worker.call(&) }
        rescue RequestCanceled
          nil
        end

        def self.fetch_one(item, fetch_item, with_worker)
          run_worker(with_worker) do |*context|
            Thread.handle_interrupt(RequestCanceled => :immediate) { fetch_item.call(*context, item) }
          end
        rescue StandardError => e
          e
        end

        def self.fetch_pending(pending, results, raise_errors:, &fetch_item)
          while (entry = pending.pop)
            item, index = entry
            results[index] = fetch_result(item, raise_errors:, &fetch_item)
          end
        rescue RequestCanceled
          raise
        rescue StandardError => e
          pending.clear
          results[index] = e
        end

        def self.fetch_result(item, raise_errors:)
          Thread.handle_interrupt(RequestCanceled => :immediate) { yield item }
        rescue RequestCanceled
          raise
        rescue StandardError => e
          raise if raise_errors

          e
        end
        private_class_method :with_workers, :start_ordered_worker, :take_result, :fetch_workers, :cancel_workers,
                             :join_canceled_worker, :run_worker, :fetch_one, :fetch_pending, :fetch_result
      end
    end
  end
end
