# frozen_string_literal: true

require 'spec_helper'

describe CircleCI::CLI::Response::Action do
  describe '#log' do
    subject(:log) { described_class.new(attributes).log }

    let(:attributes) do
      {
        'end_time' => '2026-11-23T00:00:00Z',
        'output_url' => 'https://storage.example.test/output/123?signature=a%2Bb%2Fc%3D&expires=60'
      }
    end
    let(:http) { instance_double(Net::HTTP) }
    let(:output) do
      [
        { 'message' => "first\r\n\r\nline\e[A\r\e[2K" },
        { 'message' => "#{'a' * 121}\n界", 'metadata' => ['}]"', { 'nested' => true }] }
      ]
    end
    let(:response_body) { JSON.generate(output) }
    let(:response_chunks) { response_body.each_byte.lazy.map(&:chr) }

    before do
      response = Net::HTTPOK.new('1.1', '200', 'OK')
      allow(response).to receive(:read_body) do |&read|
        response_chunks.each(&read)
      end
      allow(http).to receive(:max_retries=).with(0)
      allow(http).to receive(:finish)
      allow(Net::HTTP).to receive(:start).with('storage.example.test', 443, use_ssl: true).and_return(http)
      path = '/output/123?signature=a%2Bb%2Fc%3D&expires=60'
      allow(http).to receive(:request).with(an_instance_of(Net::HTTP::Get).and(have_attributes(path:))).and_yield(response)
    end

    it 'streams and normalizes log messages from a signed HTTPS URL' do
      expect(log).to eq("first\n\nline\n#{'a' * 121}\n界")
    end

    context 'when a valid record is followed by an invalid message' do
      let(:output) { [{ 'message' => 'first' }, { 'message' => nil }] }

      it 'raises an action log error before yielding the invalid record separator' do
        chunks = []
        expect do
          described_class.new(attributes).each_log_chunk { |chunk| chunks << chunk }
        end.to raise_error(Thor::Error, 'Action log record must contain a string message')
        expect(chunks).to eq(['first'])
      end
    end

    context 'with a per-record byte limit' do
      let(:output) { [{ 'message' => '界' * 5 }, { 'message' => '界' * 6 }] }

      before { stub_const('CircleCI::CLI::Response::LogRecords::MAX_RECORD_BYTES', 32) }

      it 'accepts records below and at the limit in the same response' do
        expect(log).to eq("#{'界' * 5}\n#{'界' * 6}")
      end

      context 'when the closing brace exceeds the limit' do
        let(:output) { [{ 'message' => "#{'界' * 6}a" }] }

        it 'counts the closing brace toward the record size' do
          expect { log }.to raise_error(Thor::Error, 'Action log record exceeds 32 bytes')
        end
      end

      context 'when an unfinished record crosses the limit' do
        let(:response_chunks) do
          Enumerator.new do |chunks|
            chunks << '[{"message":"'
            6.times { chunks << '界' }
            chunks << 'ab'
            chunks << 'c'
            raise 'Read past the oversized chunk'
          end
        end

        it 'raises an action log error as soon as the record exceeds the byte limit' do
          expect { log }.to raise_error(Thor::Error, 'Action log record exceeds 32 bytes')
        end
      end
    end

    {
      'a plain HTTP URL' => 'http://storage.example.test/output?signature=secret',
      'a malformed URL' => 'https://bad host/output?signature=secret',
      'an HTTPS URL without a hostname' => 'https:///output?signature=secret',
      'a relative URL' => '//storage.example.test/output?signature=secret',
      'a non-string URL' => 42
    }.each do |description, url|
      context "with #{description}" do
        before { attributes['output_url'] = url }

        it 'rejects the URL before connecting and omits it from the error' do
          expect { log }.to raise_error(Thor::Error, 'Action log URL must be an absolute HTTPS URL with a hostname') do |error|
            expect(error.cause).to be_nil
          end
          expect(Net::HTTP).not_to have_received(:start)
        end
      end
    end

    context 'with an empty log array' do
      let(:output) { [] }

      it 'returns an empty log' do
        expect(log).to eq('')
      end
    end

    {
      'a truncated log array' => '[{"message":"first"}',
      'a trailing comma' => '[{"message":"first"},]',
      'a non-object record' => '[42]',
      'data after the closing bracket' => '[]{}'
    }.each do |description, body|
      context "with #{description}" do
        let(:response_body) { body }

        it 'raises a parse error' do
          expect { log }.to raise_error(JSON::ParserError, 'Invalid action log JSON array')
        end
      end
    end

    context 'without an output URL' do
      let(:attributes) { {} }

      it 'returns no log without making a request' do
        expect(log).to be_nil
        expect(Net::HTTP).not_to have_received(:start)
      end
    end

    context 'with an empty output URL' do
      let(:attributes) { { 'output_url' => '' } }

      it 'returns no log without making a request' do
        expect(log).to be_nil
        expect(Net::HTTP).not_to have_received(:start)
      end
    end
  end
end
