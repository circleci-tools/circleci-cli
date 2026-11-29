# frozen_string_literal: true

require 'spec_helper'
require 'openssl'
require 'timeout'

describe 'Completed action log rendering' do
  let(:printer_class) { CircleCI::CLI::Printer::StepPrinter }
  let(:session_class) { CircleCI::CLI::Networking::HTTPClient::Session }

  it 'reads logs in order over one HTTPS connection and closes it at the end of the render' do
    with_log_server([[%w[first first-log], %w[second second-log]]]) do |origin|
      output = printer_class.new(steps(origin, 'first', 'second')).to_s

      expect(output).to match(/first.*first-log.*second.*second-log/m)
    end
  end

  it 'retries on a new connection when the reused connection closes before response headers' do
    connections = [[%w[first first-log], ['second', nil, :disconnect]], [%w[second second-log], %w[third third-log]]]
    with_log_server(connections) do |origin|
      output = printer_class.new(steps(origin, 'first', 'second', 'third')).to_s

      expect(output).to match(/first.*first-log.*second.*second-log.*third.*third-log/m)
      expect(output.scan('second-log').size).to eq(1)
    end
  end

  it 'does not replay a log after streaming part of its response' do
    with_log_server([[['first', 'partial-log', :truncate]]]) do |origin|
      output = StringIO.new
      printer = printer_class.new(steps(origin, 'first'), pretty: false)

      expect { printer.write_to(output) }.to raise_error(EOFError)
      expect(output.string.scan('partial-log').size).to eq(1)
    end
  end

  { compact: false, pretty: true }.each do |mode, pretty|
    it "retries an interrupted #{mode} log on a new connection and reuses it for the next action" do
      with_log_server([[['first', 'partial-log', :truncate]], [%w[first retried-log], %w[second next-log]]]) do |origin|
        watch = CircleCI::CLI::Command::WatchCommand.new(OpenStruct.new, nil)
        log_options = pretty ? { log_attempt: watch.method(:retry_log) } : { log_reader: watch.method(:read_compact_log) }
        printer = printer_class.new(steps(origin, 'first', 'second'), pretty:, **log_options)

        output = printer.to_s

        expect(output).to match(/first.*retried-log.*second.*next-log/m)
        expect(output).not_to include('partial-log')
      end
    end
  end

  it 'releases a connection interrupted by the log consumer before the session ends' do
    with_log_server([[%w[first first-log]], [%w[second second-log]]]) do |origin|
      first, second = steps(origin, 'first', 'second').first.actions
      session_class.open do |session|
        expect do
          first.each_log_chunk(session:) { raise Interrupt }
        end.to raise_error(Interrupt)

        expect(second.each_log_chunk(session:).to_a).to eq(['second-log'])
      end
    end
  end

  def steps(origin, *names)
    actions = names.map do |name|
      { 'type' => 'test', 'name' => name, 'status' => 'failed', 'end_time' => '2026-01-01T00:00:00Z',
        'output_url' => "#{origin}/#{name}" }
    end
    [CircleCI::CLI::Response::Step.new('actions' => actions)]
  end

  def with_log_server(connections)
    listener = TCPServer.new('127.0.0.1', 0)
    key = OpenSSL::PKey::RSA.new(2048)
    certificate = localhost_certificate(key)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key
    server = OpenSSL::SSL::SSLServer.new(listener, context)
    port = listener.addr[1]
    store = OpenSSL::X509::Store.new
    store.add_cert(certificate)
    allow(Net::HTTP).to receive(:start).and_wrap_original do |start, host, request_port, **options|
      start.call(host, request_port, nil, **options, cert_store: store)
    end
    worker = Thread.new { connections.map { |responses| serve_logs(server, responses) } }
    worker.report_on_exception = false

    Timeout.timeout(5) do
      yield "https://localhost:#{port}"
      expect(worker.value).to eq(connections.map { |responses| responses.map { |name,| "/#{name}" } })
    end
  ensure
    worker&.kill&.join if worker&.alive?
    listener&.close
  end

  def serve_logs(server, responses)
    connection = server.accept
    paths = responses.map do |_, message, fault|
      request = connection.gets("\r\n\r\n")
      break unless request

      write_log_response(connection, message, truncate: fault == :truncate) unless fault == :disconnect
      request.split[1]
    end
    raise 'Expected the client to close the connection' if !responses.last[2] && connection.gets

    paths
  ensure
    connection&.close
  end

  def write_log_response(connection, message, truncate:)
    body = JSON.generate([{ message: }])
    length = body.bytesize
    body = body.delete_suffix(']') if truncate
    connection.write("HTTP/1.1 200 OK\r\nContent-Length: #{length}\r\n\r\n#{body}")
  end

  def localhost_certificate(key)
    OpenSSL::X509::Certificate.new.tap do |certificate|
      certificate.version = 2
      certificate.serial = 1
      certificate.subject = certificate.issuer = OpenSSL::X509::Name.new([['CN', 'localhost']])
      certificate.public_key = key
      certificate.not_before = Time.now - 60
      certificate.not_after = Time.now + 3600
      certificate.sign(key, OpenSSL::Digest.new('SHA256'))
    end
  end
end
