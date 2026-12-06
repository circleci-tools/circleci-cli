# frozen_string_literal: true

require 'spec_helper'

describe CircleCI::CLI::Command::RunRequestPool do
  let(:session_class) { CircleCI::CLI::Networking::HTTPClient::Session }
  let(:session) { instance_double(session_class) }

  before do
    allow(session_class).to receive(:new).with(max_retries: 1).and_return(session)
    allow(session).to receive(:close).and_raise(IOError, 'Connection cleanup failed')
  end

  it 'returns completed outcomes in input order when session cleanup fails' do
    error = ArgumentError.new('Request failed')
    outcomes = described_class.fetch(%i[first failed last], raise_errors: false) do |worker_session, item|
      expect(worker_session).to be(session)
      raise error if item == :failed

      item
    end

    expect(outcomes).to eq([:first, error, :last])
    expect(session).to have_received(:close).exactly(3).times
  end

  it 'preserves the request error when session cleanup also fails' do
    expect do
      described_class.fetch([:failed]) { raise ArgumentError, 'Request failed' }
    end.to raise_error(ArgumentError, 'Request failed')
  end
end
