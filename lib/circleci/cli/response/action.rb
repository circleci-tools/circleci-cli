# frozen_string_literal: true

require 'circleci/cli/response/log_records'
require 'uri'

module CircleCI
  module CLI
    module Response
      class Action
        attr_reader :type, :name, :status, :index, :step, :end_time, :run_time_millis

        def initialize(hash)
          @hash = hash
          @type = hash['type']
          @name = hash['name']
          @status = hash['status']
          @index = hash['index']
          @step = hash['step']
          @end_time = hash['end_time']
          @run_time_millis = hash['run_time_millis']
        end

        def identity
          [index, step]
        end

        def log_available?
          output_url = @hash['output_url']
          !output_url.nil? && output_url != ''
        end

        def log
          return unless log_available?

          each_log_chunk.with_object(+'') { |chunk, log| log << chunk }
        end

        def each_log_chunk(session: nil)
          return enum_for(__method__, session:) unless block_given?

          return unless log_available?

          first = true
          read_log_records(session) do |record|
            message = validated_log_message(record)
            yield "\n" unless first
            yield message.gsub("\r\n", "\n").gsub("\e[A\r\e[2K", '')
            first = false
          end
        end

        def running?
          end_time.nil? && !skipped?
        end

        def skipped?
          status == 'not_run'
        end

        def failed?
          %w[timedout failed infrastructure_fail].include?(@status)
        end

        def canceled?
          @status == 'canceled'
        end

        private

        def validated_log_message(record)
          message = record['message']
          raise Thor::Error, 'Action log record must contain a string message' unless message.is_a?(String)
          raise Thor::Error, 'Action log message must be valid UTF-8' unless message.valid_encoding?

          message
        end

        def read_log_records(session, &read_record)
          url = validated_log_url
          return download_log_records(session, url, &read_record) if session

          Networking::HTTPClient::Session.open { |standalone| download_log_records(standalone, url, &read_record) }
        end

        def download_log_records(session, url, &read_record)
          records = LogRecords.new
          session.get_raw(url) do |response|
            read_log_response(response, records, &read_record)
            records.finish
          end
          completed = true
        ensure
          session.close unless completed
        end

        def read_log_response(response, records, &read_record)
          unless response.is_a?(Net::HTTPSuccess)
            raise Thor::Error, "Action log download failed (HTTP #{response.code})"
          end

          response.ignore_eof = false
          response.read_body { |chunk| records.read(chunk, &read_record) }
        end

        def validated_log_url
          output_url = @hash['output_url']
          uri = URI.parse(output_url)
          return output_url if uri.is_a?(URI::HTTPS) && !uri.hostname.to_s.empty?

          raise URI::InvalidURIError
        rescue URI::Error
          raise Thor::Error, 'Action log URL must be an absolute HTTPS URL with a hostname', cause: nil
        end
      end
    end
  end
end
