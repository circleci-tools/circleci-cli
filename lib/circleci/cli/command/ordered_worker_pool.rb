# frozen_string_literal: true

module CircleCI
  module CLI
    module Command
      class OrderedWorkerPool
        LIMIT = 4

        def self.fetch(items, raise_errors: true, with_worker: ->(&work) { work.call }, &fetch_item)
          pending = Queue.new(items.each_with_index).tap(&:close)
          results = Array.new(items.size)
          workers = Array.new([items.size, LIMIT].min) do
            start_worker(pending, results, raise_errors:, with_worker:, &fetch_item)
          end
          workers.each(&:join)
          results.each { |result| raise result if result.is_a?(StandardError) } if raise_errors
          results
        end

        def self.start_worker(pending, results, raise_errors:, with_worker:, &fetch_item)
          Thread.new do
            with_worker.call do |*context|
              fetch_pending(pending, results, raise_errors:) { |item| fetch_item.call(*context, item) }
            end
          end
        end

        def self.fetch_pending(pending, results, raise_errors:, &fetch_item)
          while (entry = pending.pop)
            item, index = entry
            results[index] = fetch_result(item, raise_errors:, &fetch_item)
          end
        rescue StandardError => e
          pending.clear
          results[index] = e
        end

        def self.fetch_result(item, raise_errors:)
          yield item
        rescue StandardError => e
          raise if raise_errors

          e
        end
        private_class_method :start_worker, :fetch_pending, :fetch_result
      end
    end
  end
end
