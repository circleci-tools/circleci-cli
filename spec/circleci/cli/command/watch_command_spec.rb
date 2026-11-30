# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

describe CircleCI::CLI::Command::WatchCommand, type: :command do
  let(:options) { OpenStruct.new(project: 'user/repo', branch: 'main', user: 'octocat', verbose: true) }

  let(:subscription_success) { 'pusher_internal:subscription_succeeded' }
  let(:session) { described_class.new(options, repository) }

  describe '.run' do
    let(:repository) { double('repository') }
    let(:client) do
      double('client', connect: nil, poll_connection_error: nil, bind: nil, unsubscribe: nil, disconnect: nil)
    end
    let(:account) { double('account', pusher_id: 'pusher-id') }
    let(:config) { Struct.new(:token).new }

    before do
      allow(CircleCi).to receive(:configure).and_yield(config)
      allow(ENV).to receive(:fetch).and_call_original
      allow(CircleCI::CLI::Response::Account).to receive(:me).and_return(account)
      allow(repository).to receive(:refresh_evicted_builds).and_return({})
      allow(repository).to receive(:builds_to_show).and_return([])
      allow(session).to receive(:sleep).with(1).and_raise(Interrupt)
      allow(described_class).to receive(:new).with(options, repository).and_return(session)
      allow(described_class).to receive(:say)
      allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
    end

    it 'initializes dependencies and closes the watcher and client on interrupt' do
      watcher = instance_double(CircleCI::CLI::Command::BuildWatcher)
      allow(session).to receive(:start_watcher_if_needed) { session.instance_variable_set(:@build_watcher, watcher) }

      expect(ENV).to receive(:fetch).with('CIRCLE_CI_TOKEN', nil).once.and_return('env-token')
      expect(described_class).not_to receive(:ask)
      expect(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new)
        .with(token: 'env-token').and_return(client)

      expect(CircleCI::CLI::Command::BuildRepository).to receive(:new)
        .with('user', 'repo', branch: 'main', user: 'octocat')
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success).ordered
      expect(client).to receive(:connect).ordered
      expect(watcher).to receive(:close).ordered
      expect(client).to receive(:unsubscribe).with('private-pusher-id').ordered
      expect(client).to receive(:disconnect).ordered
      expect(described_class).to receive(:say).with('Exited')

      described_class.run(options)

      expect(config.token).to eq('env-token')
    end

    it 'releases the subscription and client when binding fails' do
      allow(described_class).to receive(:setup_token).and_return('token')
      allow(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new).and_return(client)
      expect(client).not_to receive(:connect)
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success)
        .ordered.and_raise('bind failed')
      expect(client).to receive(:unsubscribe).with('private-pusher-id').ordered
      expect(client).to receive(:disconnect).ordered

      expect { described_class.run(options) }.to raise_error('bind failed')
    end

    context 'when the Pusher connection drops before teardown' do
      let(:socket) { instance_double(PusherClient::Socket, connect: nil, disconnect: nil) }
      let(:channel) { instance_double(PusherClient::Channel, bind: nil) }

      before do
        allow(described_class).to receive(:setup_token).and_return('token')
        allow(CircleCI::CLI::Networking::VerifiedPusherSocket).to receive(:new).and_return(socket)
        allow(socket).to receive(:subscribe).with('private-pusher-id')
        allow(socket).to receive(:[]).with('private-pusher-id').and_return(channel)
        allow(socket).to receive(:unsubscribe).with('private-pusher-id').and_raise(Errno::EPIPE)
      end

      it 'disconnects the client and exits normally on interrupt' do
        expect(socket).to receive(:disconnect)
        expect(described_class).to receive(:say).with('Exited')

        described_class.run(options)
      end

      it 'preserves the original watch failure' do
        error = RuntimeError.new('watch failed')
        allow(session).to receive(:sleep).with(1).and_raise(error)
        expect(socket).to receive(:disconnect)

        expect { described_class.run(options) }.to raise_error { |raised| expect(raised).to equal(error) }
      end
    end

    it 'prompts once and passes the same token to CircleCI and Pusher' do
      expect(ENV).to receive(:fetch).with('CIRCLE_CI_TOKEN', nil).once.and_return(nil)
      expect(described_class).to receive(:ask).with('Circle CI token ? :').once.and_return('prompted-token')
      expect(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new)
        .with(token: 'prompted-token').and_return(client)

      described_class.run(options)

      expect(config.token).to eq('prompted-token')
    end
  end

  describe 'the first watch iteration' do
    let(:client) do
      double('client', connect: nil, poll_connection_error: nil, bind: nil, unsubscribe: nil, disconnect: nil)
    end
    let(:account) { double('account', pusher_id: 'pusher-id') }
    let(:watcher) { double('watcher', close: nil) }
    let(:build_response) { CircleCI::CLI::Response::Build }
    let(:branch_build) do
      build_response.new('build_num' => 41, 'branch' => 'main', 'status' => 'running', 'user' => { 'login' => 'octocat' })
    end
    let(:other_build) do
      build_response.new('build_num' => 42, 'branch' => 'other', 'status' => 'running', 'user' => { 'login' => 'octocat' })
    end

    before do
      allow(described_class).to receive(:setup_token)
      allow(CircleCI::CLI::Response::Account).to receive(:me).and_return(account)
      allow_any_instance_of(described_class).to receive(:sleep).with(1).and_raise(Interrupt)
      allow(described_class).to receive(:say)
      allow(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new).and_return(client)
    end

    it 'starts watching a running build returned by the selected branch endpoint' do
      finished_build = build_response.new(
        'build_num' => 40, 'branch' => 'main', 'status' => 'success', 'user' => { 'login' => 'octocat' }
      )
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').and_return([branch_build, finished_build])
      expect(build_response).not_to receive(:all)
      expect(build_response).not_to receive(:get)
      expect(CircleCI::CLI::Command::BuildWatcher).to receive(:new).with(branch_build, verbose: true).and_return(watcher)
      expect(watcher).to receive(:start)

      described_class.run(options)
    end

    it 'fetches project-wide builds at startup with --all' do
      options.all = true
      expect(build_response).to receive(:all).with('user', 'repo').and_return([other_build])
      expect(build_response).not_to receive(:branch)
      expect(CircleCI::CLI::Command::BuildWatcher).to receive(:new).with(other_build, verbose: true).and_return(watcher)
      expect(watcher).to receive(:start)

      described_class.run(options)
    end

    it 'picks up a build that starts before subscription activation without a build event' do
      completed_build = build_response.new(
        'build_num' => 40, 'branch' => 'main', 'status' => 'success', 'user' => { 'login' => 'octocat' }
      )
      channel = PusherClient::Channel.new('private-pusher-id')
      recent_builds = [completed_build]
      allow(client).to receive(:bind) do |_, *events, &callback|
        events.each { |event| channel.bind(event, &callback) }
      end
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').ordered { recent_builds }
      expect(client).to receive(:connect).ordered { recent_builds = [branch_build, completed_build] }
      ticks = 0
      allow_any_instance_of(described_class).to receive(:sleep).with(1) do
        ticks += 1
        raise Interrupt if ticks == 2

        channel.dispatch(subscription_success, '{}')
      end
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').ordered do
        expect(ticks).to eq(1)
        recent_builds
      end
      expect(build_response).not_to receive(:get)
      expect(CircleCI::CLI::Command::BuildWatcher).to receive(:new).with(branch_build, verbose: true).and_return(watcher)
      expect(watcher).to receive(:start)

      described_class.run(options)
    end
  end

  describe 'account notifications' do
    let(:repository) { CircleCI::CLI::Command::BuildRepository.new('user', 'repo', branch: 'main', user: 'octocat') }
    let(:client) { double('client', connect: nil, poll_connection_error: nil, unsubscribe: nil, disconnect: nil) }
    let(:account) { double('account', pusher_id: 'pusher-id') }
    let(:running_build) do
      double('running build', build_number: 42, branch: 'main', user: 'octocat', running?: true, finished?: false)
    end
    let(:finished_build) { double('finished build', build_number: 42, finished?: true, status: 'success') }
    let(:watcher) { double('watcher', build: running_build, poll_error: nil) }

    before do
      allow(described_class).to receive(:setup_token)
      allow(described_class).to receive(:say)
      allow(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new).and_return(client)
      allow(CircleCI::CLI::Response::Account).to receive(:me).and_return(account)
    end

    it 'reports a fatal detail poll through Thor and closes the watcher without an account event' do
      build_response = CircleCI::CLI::Response::Build
      build = build_response.new(
        'username' => 'user', 'reponame' => 'repo', 'build_num' => 42, 'branch' => 'main',
        'status' => 'running', 'user' => { 'login' => 'octocat' }
      )
      active_watcher = CircleCI::CLI::Command::BuildWatcher.new(build)
      allow(CircleCI::CLI::Command::BuildWatcher).to receive(:new).and_return(active_watcher)
      allow(active_watcher).to receive(:notify_started)
      expect(active_watcher).to receive(:close).once.ordered.and_call_original
      expect(client).to receive(:unsubscribe).with('private-pusher-id').ordered
      expect(client).to receive(:disconnect).ordered
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success)
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').once.and_return([build])
      response = CircleCi::Response.new(double('HTTP response', code: '401', body: '{"message":"Unauthorized"}'))
      detail_client = instance_double(CircleCi::Build, get: response)
      expect(CircleCi::Build).to receive(:new).with('user', 'repo', 'github', 42).once.and_return(detail_client)
      watch_session = nil
      allow(described_class).to receive(:new).and_wrap_original do |new_session, *arguments|
        watch_session = new_session.call(*arguments)
        expect(watch_session).to receive(:sleep).with(1).once do
          poller = active_watcher.instance_variable_get(:@build_thread)
          expect(poller.join(5)).to eq(poller)
        end
        watch_session
      end

      expect do
        expect { CircleCI::CLI::Runner.start(%w[watch -p user/repo -b main]) }
          .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      end.to output("CircleCI API error (HTTP 401): Unauthorized\n").to_stderr
      expect(watch_session.instance_variable_get(:@build_watcher)).to be_nil
      expect(active_watcher.instance_variable_get(:@build_thread)).to be_nil
    end

    it 'ignores a retained callback from a previous watch invocation' do
      builds = CircleCI::CLI::Response::Build
      expect(builds).to receive(:branch).with('user', 'repo', 'main').once.and_return([])
      expect(builds).to receive(:branch).with('user', 'other', 'main').once.and_return([])
      other_options = options.dup
      other_options.project = 'user/other'
      other_client = double('other client', connect: nil, poll_connection_error: nil, unsubscribe: nil, disconnect: nil)
      allow(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new).and_return(client, other_client)

      previous_callback = nil
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) do |*_, &callback|
        previous_callback = callback
      end
      expect(other_client).to receive(:bind).with('private-pusher-id', 'call', subscription_success)
      ticks = 0
      allow_any_instance_of(described_class).to receive(:sleep).with(1) do
        ticks += 1
        raise Interrupt unless ticks == 2

        previous_callback.call
      end

      described_class.run(options)
      described_class.run(other_options)

      expect(ticks).to eq(3)
    end

    it 'refreshes again while the watched build is outside the recent list and its log body is stalled' do
      build_response = CircleCI::CLI::Response::Build
      attributes = {
        'username' => 'user', 'reponame' => 'repo', 'build_num' => 42, 'status' => 'running',
        'branch' => 'main', 'user' => { 'login' => 'octocat' }
      }
      recent_build = build_response.new(attributes)
      action = { 'name' => 'Test', 'type' => 'test', 'status' => 'running', 'index' => 0, 'step' => 0 }
      detail = build_response.new(attributes.merge('steps' => [{ 'name' => 'Test', 'actions' => [action] }]))
      allow(build_response).to receive(:get).with('user', 'repo', 42).and_return(detail)

      reading = Queue.new
      release = Queue.new
      response = Net::HTTPPartialContent.new('1.1', '206', 'Partial Content')
      session_class = CircleCI::CLI::Networking::HTTPClient::Session
      log_session = instance_double(session_class, close: nil)
      allow(session_class).to receive(:new).and_return(log_session)
      allow(log_session).to receive(:get_raw).and_yield(response)
      allow(response).to receive(:read_body) do
        reading << true
        release.pop
      end

      notify = nil
      allow(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) { |*_, &callback| notify = callback }
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([recent_build])
      allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
      allow(described_class).to receive(:new).with(options, repository).and_return(session)
      expect(session).to receive(:sleep).with(1).ordered do
        reading.pop
        notify.call
      end
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([])
      expect(detail).to receive(:finished?).ordered.and_call_original
      expect(session).to receive(:sleep).with(1).ordered { notify.call }
      expect(build_response).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([])
      expect(detail).to receive(:finished?).ordered.and_call_original
      expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)

      expect { Timeout.timeout(5) { described_class.run(options) } }.to output(/Start watching/).to_stdout
    end

    it 'keeps watching the last build list and retries a timed-out refresh without another notification' do
      response = CircleCI::CLI::Response::Build
      expect(response).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([running_build])
      allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
      allow(described_class).to receive(:new).with(options, repository).and_return(session)
      allow(CircleCI::CLI::Command::BuildWatcher).to receive(:new).with(running_build, verbose: true).and_return(watcher)
      allow(watcher).to receive(:close)

      notify = nil
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) { |*_, &callback| notify = callback }
      expect(watcher).to receive(:start).ordered
      expect(session).to receive(:sleep).with(1).ordered { notify.call }
      expect(response).to receive(:branch).with('user', 'repo', 'main').ordered.and_raise(Net::ReadTimeout)
      expect(watcher).to receive(:latest_detail).ordered.and_return(nil)
      expect(session).to receive(:sleep).with(1).ordered do
        expect(repository.build_for(42, recent_only: true)).to equal(running_build)
      end
      expect(response).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([finished_build])
      expect(watcher).to receive(:stop).with('success').ordered
      expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)

      described_class.run(options)
    end

    it 'surfaces a permanent API error from an event-triggered refresh' do
      response = CircleCI::CLI::Response::Build
      expect(response).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([])
      allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
      allow(described_class).to receive(:new).with(options, repository).and_return(session)
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success).and_yield
      expect(response).to receive(:branch).with('user', 'repo', 'main').ordered
        .and_raise(Thor::Error, 'CircleCI API error (HTTP 401): Unauthorized')

      expect { described_class.run(options) }.to raise_error(Thor::Error, 'CircleCI API error (HTTP 401): Unauthorized')
    end

    it 'coalesces a burst and refreshes again for a notification received during the request' do
      expect(CircleCI::CLI::Response::Build).to receive(:branch).with('user', 'repo', 'main').ordered.and_return([])
      allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
      allow(described_class).to receive(:new).with(options, repository).and_return(session)
      allow(CircleCI::CLI::Command::BuildWatcher).to receive(:new).with(running_build, verbose: true).and_return(watcher)

      notify = nil
      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) { |*_, &callback| notify = callback }
      expect(session).to receive(:sleep).with(1).ordered { 100.times { notify.call } }
      expect(CircleCI::CLI::Response::Build).to receive(:branch).with('user', 'repo', 'main').ordered do
        notify.call
        [running_build]
      end
      expect(watcher).to receive(:start).ordered
      expect(session).to receive(:sleep).with(1).ordered
      expect(CircleCI::CLI::Response::Build).to receive(:branch).with('user', 'repo', 'main').ordered
        .and_return([finished_build])
      expect(watcher).to receive(:stop).with('success').ordered
      expect(session).to receive(:sleep).with(1).ordered
      expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)

      described_class.run(options)
    end

    it 'finishes logs and reports polled completion without fetching details again' do
      response = CircleCI::CLI::Response::Build
      attributes = {
        'username' => 'user', 'reponame' => 'repo', 'branch' => 'main', 'user' => { 'login' => 'octocat' }
      }
      first = response.new(attributes.merge('build_num' => 42, 'status' => 'running'))
      second = response.new(attributes.merge('build_num' => 43, 'status' => 'running'))
      action = {
        'name' => 'Test', 'type' => 'shell', 'status' => 'success',
        'index' => 0, 'step' => 0, 'end_time' => '2024-01-01T00:00:00Z'
      }
      finished = response.new(attributes.merge(
                                'build_num' => 42, 'status' => 'success', 'lifecycle' => 'finished',
                                'steps' => [{ 'name' => 'Test', 'actions' => [action] }]
                              ))
      watcher_class = CircleCI::CLI::Command::BuildWatcher
      first_watcher = watcher_class.new(first, verbose: true)
      second_watcher = watcher_class.new(second)
      allow(watcher_class).to receive(:new).with(first, verbose: true).and_return(first_watcher)
      allow(watcher_class).to receive(:new).with(second, verbose: true).and_return(second_watcher)
      allow(first_watcher).to receive(:start) { first_watcher.send(:notify_started) }
      allow(second_watcher).to receive(:poll_build)

      expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success)
      expect(response).to receive(:branch).with('user', 'repo', 'main').once.and_return([first, second])
      allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
      allow(described_class).to receive(:new).with(options, repository).and_return(session)
      expect(response).to receive(:get).with('user', 'repo', 42).twice.and_return(first, finished)
      log_reader_class = CircleCI::CLI::Command::ActionOutput
      log_reader = instance_double(log_reader_class)
      expect(log_reader_class).to receive(:new).once.and_return(log_reader)
      expect(log_reader).to receive(:finish_output?).with(final: false).and_return(false)
      expect(log_reader).to receive(:finish_output?).with(final: true).and_yield("final output\n").and_return(true)
      expect(session).to receive(:sleep).with(1).twice.ordered { first_watcher.send(:update_build) }
      expect(session).to receive(:sleep).with(1).ordered
      expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)

      result = 'user/repo #42 has succeeded!'
      expected_output = satisfy('report success once before starting the next build') do |output|
        output.scan('Start watching user/repo #42').size == 1 && output.scan(result).size == 1 &&
          output.scan("final output\n").size == 1 &&
          output.match?(%r{Start watching user/repo #42.*final output.*#{Regexp.escape(result)}.*Start watching user/repo #43}m)
      end
      expect { described_class.run(options) }.to output(expected_output).to_stdout
    end

    {
      'timedout' => 'timed out.',
      'infrastructure_fail' => 'failed due to an infrastructure error.',
      'fixed' => 'has been fixed!'
    }.each do |status, message|
      it "reports #{status} and starts watching the next running build" do
        build_response = CircleCI::CLI::Response::Build
        attributes = {
          'username' => 'user', 'reponame' => 'repo', 'branch' => 'main', 'user' => { 'login' => 'octocat' }
        }
        first_build = build_response.new(attributes.merge('build_num' => 42, 'status' => 'running'))
        next_build = build_response.new(attributes.merge('build_num' => 43, 'status' => 'running'))
        completed_build = build_response.new(attributes.merge(
                                               'build_num' => 42, 'status' => status, 'lifecycle' => 'finished'
                                             ))
        allow(build_response).to receive(:branch).with('user', 'repo', 'main')
          .and_return([first_build], [completed_build, next_build])
          allow(CircleCI::CLI::Command::BuildRepository).to receive(:new).and_return(repository)
          allow(described_class).to receive(:new).with(options, repository).and_return(session)
        expect(build_response).to receive(:get).with('user', 'repo', 42).twice.and_invoke(
          ->(*) { raise Net::ReadTimeout }, ->(*) { completed_build }
        )
        allow_any_instance_of(CircleCI::CLI::Command::BuildWatcher).to receive(:start) do |build_watcher|
          build_watcher.send(:notify_started)
        end

        notify = nil
        expect(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) { |*_, &callback| notify = callback }
        expect(session).to receive(:sleep).with(1).twice.ordered { notify.call }
        expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)

        expect { described_class.run(options) }.to output(
          /Start watching user\/repo #42.*user\/repo #42 #{Regexp.escape(message)}.*Start watching user\/repo #43/m
        ).to_stdout
      end
    end
  end

  describe 'a watched build outside the recent-build window' do
    it 'keeps watching while running, reports completion once, and starts the next build' do
      response = CircleCI::CLI::Response::Build
      first = response.new('username' => 'user', 'reponame' => 'repo', 'build_num' => 1, 'status' => 'running')
      second = response.new('username' => 'user', 'reponame' => 'repo', 'build_num' => 2, 'status' => 'running')
      finished = response.new(
        'username' => 'user', 'reponame' => 'repo', 'build_num' => 1, 'status' => 'timedout', 'lifecycle' => 'finished'
      )
      allow(response).to receive(:all).with('user', 'repo').and_return([first], [second])
      expect(response).to receive(:get).with('user', 'repo', 1).twice.and_return(first, finished)
      repository = CircleCI::CLI::Command::BuildRepository.new('user', 'repo')
      watcher_class = CircleCI::CLI::Command::BuildWatcher
      first_watcher = watcher_class.new(first)
      second_watcher = watcher_class.new(second)
      allow(first_watcher).to receive(:start) { first_watcher.send(:notify_started) }
      allow(second_watcher).to receive(:poll_build)
      allow(watcher_class).to receive(:new).with(first, verbose: true).and_return(first_watcher)
      allow(watcher_class).to receive(:new).with(second, verbose: true).and_return(second_watcher)
      session = described_class.new(options, repository)

      expect(first_watcher).to receive(:puts).with(a_string_including('Start watching user/repo #1')).ordered
      expect(first_watcher).to receive(:puts).with(a_string_including('user/repo #1 timed out.')).once.ordered
      expect(second_watcher).to receive(:puts).with(a_string_including('Start watching user/repo #2')).ordered
      expect(session).not_to receive(:puts)

      session.send(:start_watcher_if_needed)
      repository.update
      first_watcher.send(:update_build)
      session.send(:stop_existing_watcher_if_needed)
      session.send(:start_watcher_if_needed)
      expect(session.instance_variable_get(:@build_watcher)).to eq(first_watcher)

      first_watcher.send(:update_build)
      2.times do
        session.send(:stop_existing_watcher_if_needed)
        session.send(:start_watcher_if_needed)
      end
      expect(session.instance_variable_get(:@build_watcher)).to eq(second_watcher)
    end
  end

  describe 'a background build outside the recent-build window' do
    let(:response) { CircleCI::CLI::Response::Build }
    let(:watcher_class) { CircleCI::CLI::Command::BuildWatcher }
    let(:attributes) do
      { 'username' => 'user', 'reponame' => 'repo', 'branch' => 'main', 'user' => { 'login' => 'octocat' } }
    end
    let(:initial_status) { 'running' }
    let(:background) { response.new(attributes.merge('build_num' => 2, 'status' => initial_status)) }

    let(:foreground) { response.new(attributes.merge('build_num' => 1, 'status' => 'running')) }
    let(:repository) do
      allow(response).to receive(:branch).with('user', 'repo', 'main').and_return([foreground, background], [])
      repository = CircleCI::CLI::Command::BuildRepository.new('user', 'repo', branch: 'main', user: 'octocat')
      repository.watch(1)
      repository.update
      repository.mark_as_shown(1)
      repository
    end

    it 'reports a completed build once without starting a watcher' do
      completed = response.new(attributes.merge('build_num' => 2, 'status' => 'success'))
      expect(response).to receive(:get).with('user', 'repo', 2).once.and_return(completed)
      expect(watcher_class).not_to receive(:new)

      result = 'Result of user/repo #2 completed in background'
      expected_output = satisfy('print the completed build once') { |output| output.scan(result).size == 1 }
      expect do
        2.times { session.send(:start_watcher_if_needed) }
      end.to output(expected_output).to_stdout
    end

    context 'when the build is initially waiting' do
      let(:initial_status) { 'not_running' }

      it 'waits out the evicted-refresh interval before noticing the build has started running' do
        running = response.new(attributes.merge('build_num' => 2, 'status' => 'running'))
        watcher = instance_double(watcher_class)
        interval = CircleCI::CLI::Command::BuildRepository::EVICTED_REFRESH_INTERVAL
        expect(response).to receive(:get).with('user', 'repo', 2).twice.and_return(background, running)
        expect(watcher_class).to receive(:new).with(running, verbose: true).and_return(watcher)
        expect(watcher).to receive(:start)

        interval.times do
          session.send(:start_watcher_if_needed)
          expect(session.instance_variable_get(:@build_watcher)).to be_nil
        end
        session.send(:start_watcher_if_needed)
        expect(session.instance_variable_get(:@build_watcher)).to eq(watcher)
      end
    end
  end

  describe 'background builds during watch' do
    include_context 'tracking log spools'

    let(:response) { CircleCI::CLI::Response::Build }
    let(:attributes) { { 'username' => 'user', 'reponame' => 'repo' } }
    let(:background) { response.new(attributes.merge('build_num' => 1, 'status' => 'not_running')) }
    let(:completed) { response.new(attributes.merge('build_num' => 1, 'status' => 'success')) }
    let(:live) { response.new(attributes.merge('build_num' => 2, 'status' => 'running')) }
    let(:later_completed) { response.new(attributes.merge('build_num' => 3, 'status' => 'success')) }
    let(:repository) { CircleCI::CLI::Command::BuildRepository.new('user', 'repo') }
    let(:client) { double('client', connect: nil, poll_connection_error: nil, unsubscribe: nil, disconnect: nil) }
    let(:watcher_class) { CircleCI::CLI::Command::BuildWatcher }
    let(:watcher) { instance_double(watcher_class, build: live, poll_error: nil, latest_detail: nil, close: nil) }

    before do
      allow(CircleCI::CLI::Response::Account).to receive(:me).and_return(double(pusher_id: 'pusher-id'))
      allow(CircleCI::CLI::Networking::CircleCIPusherClient).to receive(:new).with(token: 'token').and_return(client)
      allow(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success).and_yield
      allow(response).to receive(:all).with('user', 'repo').and_return([background], recent_builds)
    end

    context 'with a background action log' do
      let(:recent_builds) { [completed, live] }
      let(:log_url) { 'https://circleci.com/output/test' }
      let(:action) { { 'name' => 'Test', 'status' => 'failed', 'output_url' => log_url } }
      let(:completed_detail) do
        response.new(attributes.merge('build_num' => 1, 'status' => 'success', 'steps' => [{ 'actions' => [action] }]))
      end
      let(:log_response) { Net::HTTPOK.new('1.1', '200', 'OK') }
      let(:log_session) { instance_double(CircleCI::CLI::Networking::HTTPClient::Session, close: nil) }

      before do
        allow(CircleCI::CLI::Networking::HTTPClient::Session).to receive(:new).and_return(log_session)
      end

      it 'resets the spool on retry, caps serialized records in compact mode, and removes the spool' do
        options.verbose = false
        track_log_spool('circleci-watch-log')
        stub_const('CircleCI::CLI::Command::WatchCommand::MAX_BACKGROUND_LOG_BYTES', 15)
        expect(response).to receive(:get).with('user', 'repo', 1).once.and_return(completed_detail)
        expect(session).to receive(:sleep).with(1).and_raise(Interrupt)
        allow(watcher_class).to receive(:new).with(live, verbose: false).and_return(watcher)
        allow(watcher).to receive(:start)
        retry_response = Net::HTTPOK.new('1.1', '200', 'OK')
        expect(retry_response).to receive(:read_body) do |&read|
          read.call('[{"message":"stale"},')
          raise Net::ReadTimeout
        end
        allow(log_response).to receive(:read_body)
          .and_yield(JSON.generate([{ 'message' => 'éé' }, { 'message' => 'omitted' }]))
        expect(log_session).to receive(:get_raw).with(log_url).ordered.and_yield(retry_response)
        expect(log_session).to receive(:get_raw).with(log_url).ordered.and_yield(log_response)

        results = satisfy('show the retained log followed by a truncation notice') do |output|
          output.include?("éé\n[Log truncated:") && !output.include?('stale') && !output.include?('omitted')
        end
        expect { expect { session.run('token') }.to raise_error(Interrupt) }.to output(results).to_stdout
        expect(spool_write_positions).to eq([8, 7, 12])
        expect_log_spools_removed
      end
    end

    [false, true].each do |verbose|
      context "when temporary log storage is full in #{verbose ? 'verbose' : 'compact'} mode" do
        let(:recent_builds) { [completed] }
        let(:spool_prefix) { verbose ? 'circleci-build' : 'circleci-watch-log' }
        let(:log_url) { 'https://circleci.com/output/test' }
        let(:log_session) { instance_double(CircleCI::CLI::Networking::HTTPClient::Session, close: nil) }

        before do
          options.verbose = verbose
          subscription = nil
          allow(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) do |&callback|
            subscription = callback
            subscription.call
          end
          expect(session).to receive(:sleep).with(1).ordered do
            allow(response).to receive(:all).with('user', 'repo').and_return([completed, later_completed])
            subscription.call
          end
          expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)
          [1, 3].each do |number|
            action = { 'name' => 'Test', 'status' => 'failed', 'output_url' => "#{log_url}/#{number}" }
            steps = [{ 'actions' => [action] }]
            detail = response.new(attributes.merge('build_num' => number, 'status' => 'success', 'steps' => steps))
            expect(response).to receive(:get).with('user', 'repo', number).once.and_return(detail)
          end
          allow(CircleCI::CLI::Networking::HTTPClient::Session).to receive(:new).and_return(log_session)
        end

        def expect_log_download(number, message)
          download = Net::HTTPOK.new('1.1', '200', 'OK')
          allow(download).to receive(:read_body).and_yield(JSON.generate([{ message: }]))
          expect(log_session).to receive(:get_raw).with("#{log_url}/#{number}").once.and_yield(download)
        end

        def expect_watch_to_continue
          expect_log_download(3, "later build log\n")
          results = satisfy('report both builds once and render the later log') do |output|
            output.scan(%r{Result of user/repo #(\d+) completed in background}).flatten == %w[1 3] &&
              output.include?('later build log') && !output.include?('partial test log')
          end
          warning = "Warning: Log output omitted for user/repo #1 because temporary storage is full.\n"
          expect do
            expect { session.run('token') }.to raise_error(Interrupt)
          end.to output(warning).to_stderr.and output(results).to_stdout
        end

        it 'continues watching when creating the spool fails' do
          allow(Tempfile).to receive(:create).and_call_original
          expect(Tempfile).to receive(:create).with(spool_prefix, any_args).once.and_raise(Errno::ENOSPC)
          expect(Tempfile).to receive(:create).with(spool_prefix, any_args).once.and_call_original

          expect_watch_to_continue
        end

        it 'removes the incomplete spool and continues watching when writing fails' do
          allow(Tempfile).to receive(:create).and_call_original
          expect(Tempfile).to receive(:create).with(spool_prefix, any_args).once
            .and_wrap_original do |create, *args, **kwargs, &use|
            create.call(*args, **kwargs) do |file|
              spool_paths << file.path
              expect(file).to receive(:puts).once.and_wrap_original do |write, *lines|
                write.call(*lines)
                raise Errno::ENOSPC
              end
              use.call(file)
            end
          end
          expect(Tempfile).to receive(:create).with(spool_prefix, any_args).once.and_call_original
          expect_log_download(1, "partial test log\n")

          expect_watch_to_continue
          expect_log_spools_removed
        end
      end
    end

    shared_examples 'a rejected background action log' do
      let(:recent_builds) { [completed, live] }
      let(:log_url) { 'https://circleci.com/output/test' }
      let(:action) { { 'name' => 'Test', 'status' => 'failed', 'output_url' => log_url } }
      let(:completed_detail) do
        response.new(attributes.merge('build_num' => 1, 'status' => 'success', 'steps' => [{ 'actions' => [action] }]))
      end

      it 'warns once, omits the partial log, and renders a later completion on the next refresh' do
        track_log_spool(options.verbose ? 'circleci-build' : 'circleci-watch-log')
        subscription = nil
        allow(client).to receive(:bind).with('private-pusher-id', 'call', subscription_success) do |&callback|
          subscription = callback
          subscription.call
        end
        expect(session).to receive(:sleep).with(1).ordered do
          allow(response).to receive(:all).with('user', 'repo').and_return([completed, live, later_completed])
          subscription.call
        end
        expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)
        allow(watcher_class).to receive(:new).with(live, verbose: options.verbose).and_return(watcher)
        allow(watcher).to receive(:start)
        allow(watcher).to receive(:disable_step_line_rewrites) unless options.verbose
        expect(response).to receive(:get).with('user', 'repo', 1).once.and_return(completed_detail)
        expect(response).to receive(:get).with('user', 'repo', 3).once.and_return(later_completed)

        log_response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(log_response).to receive(:read_body).and_yield(log_body)
        log_session = instance_double(CircleCI::CLI::Networking::HTTPClient::Session, close: nil)
        allow(CircleCI::CLI::Networking::HTTPClient::Session).to receive(:new).and_return(log_session)
        expect(log_session).to receive(:get_raw).with(log_url).once.and_yield(log_response)

        results = satisfy('print both background results in order without the partial log') do |output|
          output.scan(%r{Result of user/repo #(\d+) completed in background}).flatten == %w[1 3] &&
            output.include?('Test') && !output.include?('partial test log')
        end
        expect do
          expect { session.run('token') }.to raise_error(Interrupt)
        end.to output("Warning: Could not download log for Test.\n").to_stderr.and output(results).to_stdout
        expect_log_spools_removed
      end
    end

    {
      'truncated JSON' => '',
      'a missing message' => ',{}]',
      'a null message' => ',{"message":null}]',
      'a numeric message' => ',{"message":42}]'
    }.each do |description, suffix|
      context "when a background action log contains #{description}" do
        let(:log_body) { '[{"message":"partial test log"}' + suffix }

        include_examples 'a rejected background action log'

        context 'in compact mode' do
          let(:options) { super().dup.tap { |options| options.verbose = false } }

          include_examples 'a rejected background action log'
        end
      end
    end

    context 'when rendering a verbose background log' do
      let(:recent_builds) { [completed] }
      let(:log_url) { 'https://circleci.com/output/test' }
      let(:action) { { 'name' => 'Test', 'type' => 'test', 'status' => 'success', 'output_url' => log_url } }
      let(:earlier_log_url) { 'https://circleci.com/output/setup' }
      let(:detail) do
        earlier_action = action.merge('name' => 'Setup', 'output_url' => earlier_log_url)
        steps = [{ 'actions' => [earlier_action, action] }]
        response.new(attributes.merge('build_num' => 1, 'status' => 'success', 'steps' => steps))
      end
      let(:log_session) { instance_double(CircleCI::CLI::Networking::HTTPClient::Session, close: nil) }

      before do
        allow(response).to receive(:get).with('user', 'repo', 1).and_return(detail)
        allow(session).to receive(:sleep).with(1).and_raise(Interrupt)
        allow(CircleCI::CLI::Networking::HTTPClient::Session).to receive(:new).and_return(log_session)
        allow(log_session).to receive(:get_raw).with(earlier_log_url).and_yield(log_response("setup log\n"))
      end

      def log_response(message, error: nil)
        response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(response).to receive(:read_body) do |&read|
          read.call(JSON.generate([{ message: }]))
          raise error if error
        end
        response
      end

      def expected_result(steps)
        title = '✅ Result of user/repo #1 completed in background'
        header = CircleCI::CLI::Printer::BuildPrinter.header_for(completed, title)
        table = CircleCI::CLI::Printer::StepPrinter.new(steps, verbose: true).to_s
        "#{header}\n#{table}\n"
      end

      it 'renders a large log with just the table spool' do
        message = (1..5000).map { |number| "Log line #{number} – #{'x' * 130}" }.join("\n")
        download = log_response(message)
        allow(log_session).to receive(:get_raw).with(log_url).and_yield(download)
        expected = expected_result(detail.steps)

        expect(Tempfile).to receive(:create).with('circleci-build', encoding: Encoding::UTF_8, binmode: true)
                           .once.and_call_original
        expect(log_session).to receive(:get_raw).with(log_url).once.and_yield(download)

        expect { expect { session.run('token') }.to raise_error(Interrupt) }.to output(expected).to_stdout
      end

      it 'caps the shared table spool after retrying a verbose log and removes it' do
        track_log_spool('circleci-build')
        stub_const('CircleCI::CLI::Printer::StepTable::MAX_LOG_BYTES', 20)
        partial = log_response("stale\n", error: Net::ReadTimeout.new)
        download = log_response("éé\nomitted log\n")
        expect(log_session).to receive(:get_raw).with(log_url).ordered.and_yield(partial)
        expect(log_session).to receive(:get_raw).with(log_url).ordered.and_yield(download)

        results = satisfy('show the earlier log, retained lines, and a truncation notice') do |output|
          output.include?('setup log') && output.include?('éé') && output.include?('[Log truncated:') &&
            !output.include?('stale') && !output.include?('partial') && !output.include?('omitted log')
        end
        expect { expect { session.run('token') }.to raise_error(Interrupt) }.to output(results).to_stdout
        expect(spool_write_positions).to eq([10, 16, 15])
        expect(spool_paths.size).to eq(1)
        expect_log_spools_removed
      end

      it 'discards partial lines and their width before retrying a log' do
        download = log_response("first line\nsecond line")
        allow(log_session).to receive(:get_raw).with(log_url).and_yield(download)
        expected = expected_result(detail.steps)
        partial = log_response("first line\n#{'x' * 120}\nsecond line\r", error: Net::ReadTimeout.new)

        expect(log_session).to receive(:get_raw).with(log_url).ordered.and_yield(partial)
        expect(log_session).to receive(:get_raw).with(log_url).ordered.and_yield(download)

        expect do
          expect { session.run('token') }.to raise_error(Interrupt)
        end.to output(expected).to_stdout.and output('').to_stderr
      end

      it 'warns once and renders the table without a partial log when both attempts fail' do
        allow(log_session).to receive(:get_raw).with(log_url).and_yield(log_response(''))
        expected = expected_result(detail.steps)
        partial = log_response("#{'x' * 120}\npartial line\nunfinished", error: Net::ReadTimeout.new)

        expect(log_session).to receive(:get_raw).with(log_url).twice.and_yield(partial)

        expect do
          expect { session.run('token') }.to raise_error(Interrupt)
        end.to output(expected).to_stdout.and output("Warning: Could not download log for Test.\n").to_stderr
      end
    end

    shared_examples 'retrying a background detail request' do
      it 'starts the live build and reports other completions while retrying a failed detail request' do
        expect(response).to receive(:get).with('user', 'repo', 1).ordered.and_raise(SocketError)
        expect(response).to receive(:get).with('user', 'repo', 3).once.ordered.and_return(later_completed)
        expect(watcher_class).to receive(:new).with(live, verbose: true).ordered.and_return(watcher)
        expect(watcher).to receive(:start).ordered
        expect(session).to receive(:sleep).with(1).ordered
        expect(response).to receive(:get).with('user', 'repo', 1).ordered.and_raise(Net::ReadTimeout)
        expect(session).to receive(:sleep).with(1).ordered
        expect(response).to receive(:get).with('user', 'repo', 1).ordered.and_return(completed)
        expect(session).to receive(:sleep).with(1).ordered
        expect(session).to receive(:sleep).with(1).ordered.and_raise(Interrupt)

        results = satisfy('print each background result once in completion order') do |output|
          output.scan(%r{Result of user/repo #(\d+) completed in background}).flatten == %w[3 1]
        end
        expect do
          expect { session.run('token') }.to raise_error(Interrupt)
        end.to output(results).to_stdout
      end

      it 'surfaces a permanent detail failure' do
        error = Thor::Error.new('CircleCI API error (HTTP 401): Unauthorized')
        expect(response).to receive(:get).with('user', 'repo', 1).once.and_raise(error)
        expect(watcher_class).not_to receive(:new)

        expect { session.run('token') }.to raise_error(error)
      end
    end

    context 'when the background build has dropped out of the recent list' do
      let(:recent_builds) { [live, later_completed] }

      include_examples 'retrying a background detail request'
    end

    context 'when the background build finished in the recent list' do
      let(:recent_builds) { [completed, live, later_completed] }

      include_examples 'retrying a background detail request'
    end
  end

  describe '#stop_existing_watcher_if_needed' do
    let(:build) { double('build', build_number: 42) }
    let(:watcher) { double('watcher', build:, poll_error: nil) }
    let(:repository) { double('repository') }
    let(:finished_build) { double('finished_build', build_number: 42, finished?: true, status: 'success') }

    it 'stops the current watcher when the tracked build has finished' do
      session.instance_variable_set(:@build_watcher, watcher)

      expect(repository).to receive(:build_for).with(42, recent_only: true).and_return(finished_build)
      expect(watcher).to receive(:stop).with('success')
      expect(repository).to receive(:mark_as_shown).with(42)

      session.send(:stop_existing_watcher_if_needed)

      expect(session.instance_variable_get(:@build_watcher)).to be_nil
    end
  end

  describe '#start_watcher_if_needed' do
    let(:waiting_build) { double('waiting_build', finished?: false, running?: false) }
    let(:running_build) { double('running_build', finished?: false, running?: true, build_number: 42) }
    let(:repository) { double('repository') }
    let(:build_watcher) { double('build_watcher', start: nil) }

    before { allow(repository).to receive(:refresh_evicted_builds).and_return({}) }

    it 'starts a watcher for the first running build that has not been shown' do
      allow(CircleCI::CLI::Command::BuildWatcher).to receive(:new).and_return(build_watcher)

      expect(repository).to receive(:builds_to_show).and_return([waiting_build, running_build])
      expect(repository).to receive(:watch).with(42).and_return(running_build)
      expect(CircleCI::CLI::Command::BuildWatcher).to receive(:new)
        .with(running_build, verbose: true)
      expect(build_watcher).to receive(:start)

      session.send(:start_watcher_if_needed)

      expect(session.instance_variable_get(:@build_watcher)).to eq(build_watcher)
    end

    it 'prints a newly completed build only once when no live build is available' do
      build_response = CircleCI::CLI::Response::Build
      finished_build = build_response.new(
        'username' => 'user', 'reponame' => 'repo', 'build_num' => 42, 'status' => 'success'
      )
      allow(build_response).to receive(:all).with('user', 'repo').and_return([], [finished_build])
      real_repository = CircleCI::CLI::Command::BuildRepository.new('user', 'repo')
      real_repository.update
      session = described_class.new(options, real_repository)
      expect(build_response).to receive(:get).with('user', 'repo', 42).once.and_return(finished_build)
      expect(CircleCI::CLI::Command::BuildWatcher).not_to receive(:new)

      result = 'Result of user/repo #42 completed in background'
      expected_output = satisfy('print the completed build once') { |output| output.scan(result).size == 1 }
      expect do
        2.times { session.send(:start_watcher_if_needed) }
      end.to output(expected_output).to_stdout
    end

    it 'processes pending completions when there is no running build' do
      finished_build = double('finished_build', finished?: true)

      expect(repository).to receive(:builds_to_show).and_return([finished_build])
      expect(session).to receive(:show_interrupted_build_results)
      expect(CircleCI::CLI::Command::BuildWatcher).not_to receive(:new)

      session.send(:start_watcher_if_needed)
    end
  end

  describe '#show_interrupted_build_results' do
    let(:options) { OpenStruct.new(verbose: verbose) }
    let(:running_build) { double('running_build', finished?: false) }
    let(:finished_build) do
      double(
        'finished_build',
        finished?: true,
        username: 'user',
        reponame: 'repo',
        build_number: 42,
        project_name: 'user/repo'
      )
    end
    let(:repository) { double('repository') }
    let(:action_status) { 'failed' }
    let(:step) do
      CircleCI::CLI::Response::Step.new({
        'actions' => [
          { 'name' => 'Setup', 'status' => 'success', 'index' => 0, 'step' => 1,
            'output_url' => 'https://circleci.com/output/setup' },
          { 'name' => 'Test', 'status' => action_status, 'index' => 1, 'step' => 1,
            'output_url' => 'https://circleci.com/output/test', 'end_time' => '2026-11-23T00:00:00Z' },
          { 'name' => 'Deploy', 'status' => 'not_run' }
        ]
      })
    end
    let(:response_build) { double('response_build', steps: [step], build_number: 42) }
    let(:verbose) { false }
    let(:builds) { [running_build, finished_build] }

    def log_response(message)
      Net::HTTPOK.new('1.1', '200', 'OK').tap do |response|
        allow(response).to receive(:read_body).and_yield(JSON.generate([{ 'message' => message }]))
      end
    end

    let(:log_session) { instance_double(CircleCI::CLI::Networking::HTTPClient::Session, close: nil) }

    before do
      allow(CircleCI::CLI::Networking::HTTPClient::Session).to receive(:new).and_return(log_session)
      allow(log_session).to receive(:get_raw)
        .with('https://circleci.com/output/setup').and_yield(log_response("setup log\e[2K"))
      allow(log_session).to receive(:get_raw)
        .with('https://circleci.com/output/test').and_yield(log_response('test log <%= "log" %>'))

      expect(CircleCI::CLI::Printer::BuildPrinter).to receive(:header_for)
        .with(finished_build, a_string_including('Result of user/repo #42 completed in background'))
        .and_return('header output <%= "metadata" %>')
      expect(repository).to receive(:mark_as_shown).with(42)
    end

    it 'prints only failed action logs by default' do
      expect(CircleCI::CLI::Response::Build).to receive(:get).with('user', 'repo', 42).and_return(response_build)
      expect(log_session).not_to receive(:get_raw).with('https://circleci.com/output/setup')

      expect { session.send(:show_interrupted_build_results, builds, {}) }
        .to output(satisfy do |output|
          output.include?('header output <%= "metadata" %>') &&
            output.scan('test log <%= "log" %>').size == 1 && !output.include?('setup log')
        end).to_stdout
    end

    context 'when the action failed due to an infrastructure error' do
      let(:action_status) { 'infrastructure_fail' }

      it 'prints the action log by default' do
        allow(CircleCI::CLI::Response::Build).to receive(:get).with('user', 'repo', 42).and_return(response_build)

        expect { session.send(:show_interrupted_build_results, builds, {}) }
          .to output(a_string_including('test log <%= "log" %>')).to_stdout
      end
    end

    def partial_log_response
      Net::HTTPOK.new('1.1', '200', 'OK').tap do |response|
        allow(response).to receive(:read_body) do |&read_chunk|
          read_chunk.call(JSON.generate([{ 'message' => 'test log <%= "log" %>' }]).delete_suffix(']'))
          raise Net::ReadTimeout
        end
      end
    end

    it 'prints the header, action, and log once after a timeout with partial data' do
      expect(log_session).to receive(:get_raw).with('https://circleci.com/output/test').ordered
        .and_yield(partial_log_response)
      expect(log_session).to receive(:get_raw).with('https://circleci.com/output/test').ordered
        .and_yield(log_response('test log <%= "log" %>'))

      expect { session.send(:show_interrupted_build_results, builds, { 42 => response_build }) }
        .to output(satisfy do |output|
          ['header output', 'Test', 'test log <%= "log" %>'].all? { |text| output.scan(text).size == 1 }
        end).to_stdout
    end

    it 'reports an exhausted log and continues reporting completed builds' do
      next_build = instance_double(CircleCI::CLI::Response::Build, finished?: true, build_number: 43,
                                                                  project_name: 'user/repo')
      next_detail = instance_double(CircleCI::CLI::Response::Build, steps: [])
      expect(log_session).to receive(:get_raw).with('https://circleci.com/output/test')
        .twice.and_yield(partial_log_response)
      expect(CircleCI::CLI::Printer::BuildPrinter).to receive(:header_for)
        .with(next_build, a_string_including('Result of user/repo #43 completed in background'))
        .and_return('next build header')
      expect(repository).to receive(:mark_as_shown).with(43)

      expect do
        session.send(:show_interrupted_build_results, [finished_build, next_build],
                     { 42 => response_build, 43 => next_detail })
      end.to output("Warning: Could not download log for Test.\n").to_stderr
        .and output(satisfy do |output|
          output.match?(/header output.*Test.*next build header/m) && !output.include?('test log')
        end).to_stdout
    end

    it 'reports an action denied with HTTP 403 and continues reporting completed builds' do
      next_build = instance_double(CircleCI::CLI::Response::Build, finished?: true, build_number: 43,
                                                                  project_name: 'user/repo')
      next_detail = instance_double(CircleCI::CLI::Response::Build, steps: [])
      forbidden_response = Net::HTTPForbidden.new('1.1', '403', 'Forbidden')
      expect(log_session).to receive(:get_raw).with('https://circleci.com/output/test')
        .once.and_yield(forbidden_response)
      expect(CircleCI::CLI::Printer::BuildPrinter).to receive(:header_for)
        .with(next_build, a_string_including('Result of user/repo #43 completed in background'))
        .and_return('next build header')
      expect(repository).to receive(:mark_as_shown).with(43)

      expect do
        session.send(:show_interrupted_build_results, [finished_build, next_build],
                     { 42 => response_build, 43 => next_detail })
      end.to output("Warning: Could not download log for Test.\n").to_stderr
        .and output(satisfy do |output|
          output.match?(/header output.*Test.*next build header/m) && !output.include?('test log')
        end).to_stdout
    end

    it 'preserves the background result when a live step completes afterward' do
      attributes = { 'username' => 'user', 'reponame' => 'repo', 'build_num' => 43 }
      build_class = CircleCI::CLI::Response::Build
      watcher = CircleCI::CLI::Command::BuildWatcher.new(build_class.new(attributes))
      session.instance_variable_set(:@build_watcher, watcher)
      running = { 'name' => 'Live test', 'actions' => [{ 'status' => 'running' }] }
      completed = running.merge('actions' => [{ 'status' => 'success', 'end_time' => '2024-01-01T00:00:00Z' }])
      allow(build_class).to receive(:get).with('user', 'repo', 43).and_return(
        build_class.new(attributes.merge('steps' => [running])),
        build_class.new(attributes.merge('steps' => [completed]))
      )
      completed_line = CircleCI::CLI::Printer.colorize_green('Live test')

      expect do
        watcher.send(:update_build)
        session.send(:show_interrupted_build_results, builds, { 42 => response_build })
        watcher.send(:update_build)
      end.to output(/\ALive test\n.*test log <%= "log" %>\n.*\n#{Regexp.escape(completed_line)}\n\z/m).to_stdout
    ensure
      watcher&.close
    end

    context 'with verbose enabled' do
      let(:verbose) { true }

      it 'discards a log with invalid UTF-8 and continues reporting completed builds' do
        download = Net::HTTPOK.new('1.1', '200', 'OK')
        body = "[{\"message\":\"partial log\"},{\"message\":\"invalid \xFF\"}]".b
        allow(download).to receive(:read_body).and_yield(body)
        expect(log_session).to receive(:get_raw).with('https://circleci.com/output/test').once.and_yield(download)
        next_build = instance_double(CircleCI::CLI::Response::Build, finished?: true, build_number: 43,
                                                                    project_name: 'user/repo')
        next_detail = instance_double(CircleCI::CLI::Response::Build, steps: [])
        expect(CircleCI::CLI::Printer::BuildPrinter).to receive(:header_for)
          .with(next_build, a_string_including('Result of user/repo #43 completed in background'))
          .and_return('next build header')
        expect(repository).to receive(:mark_as_shown).with(43)

        expect do
          session.send(:show_interrupted_build_results, [finished_build, next_build],
                       { 42 => response_build, 43 => next_detail })
        end.to output("Warning: Could not download log for Test.\n").to_stderr
          .and output(satisfy do |output|
            output.match?(/header output.*Test.*next build header/m) && !output.include?('partial log')
          end).to_stdout
      end

      it 'prints both successful and failed action logs with control characters escaped' do
        expect(CircleCI::CLI::Response::Build).not_to receive(:get)

        expect { session.send(:show_interrupted_build_results, builds, { 42 => response_build }) }
          .to output(satisfy do |output|
            output.scan('setup log\x1B[2K').size == 1 && output.scan('test log <%= "log" %>').size == 1 &&
              output.include?('Deploy')
          end).to_stdout
      end
    end
  end
end
