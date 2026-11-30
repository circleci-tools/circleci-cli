# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

describe CircleCI::CLI::Command::RunRequestPool do
  it 'cancels active work and joins the worker before closing the session pool' do
    stub_const("#{described_class}::LIMIT", 1)
    session_pool = CircleCI::CLI::Networking::HTTPClient::SessionPool
    blocked = Queue.new
    started = Queue.new
    events = Queue.new
    worker = nil
    allow(session_pool).to receive(:new).and_wrap_original do |new_pool, **options|
      new_pool.call(**options).tap do |pool|
        allow(pool).to receive(:close).and_wrap_original do |close|
          events << [:pool_closed, worker&.alive?]
          close.call
        end
      end
    end

    caller_thread = Thread.new do
      session_pool.open do
        described_class.fetch(%i[active queued]) do |_session, item|
          events << item
          started << Thread.current
          blocked.pop
        ensure
          events << :task_cleanup
        end
      end
    rescue Interrupt
      :interrupted
    end

    worker = Timeout.timeout(5) { started.pop }
    caller_thread.raise(Interrupt)

    expect(Timeout.timeout(5) { caller_thread.value }).to eq(:interrupted)
    expect(Array.new(events.size) { events.pop }).to eq([:active, :task_cleanup, [:pool_closed, false]])
  ensure
    blocked&.close
    caller_thread&.join
    worker&.join
  end
end
