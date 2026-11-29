# frozen_string_literal: true

require 'spec_helper'

describe CircleCI::CLI::Command::BuildRepository do
  let(:build) do
    CircleCI::CLI::Response::Build.new(
      {
        'username' => 'unhappychoice',
        'reponame' => 'default_reponame_from_api',
        'status' => 'running',
        'build_num' => 1234,
        'branch' => 'master',
        'author_name' => 'unhappychoice',
        'build_time_millis' => 23_900,
        'start_time' => 100_000,
        'steps' => [
          {
            'status' => 'success',
            'actions' => [
              { 'type' => 'build', 'name' => 'Build', 'status' => 'success', 'run_time_millis' => 300 }
            ]
          },
          {
            'status' => 'success',
            'actions' => [
              { 'type' => 'test', 'name' => 'Test', 'status' => 'success', 'run_time_millis' => 22_200 }
            ]
          }
        ]
      }
    )
  end

  before do
    allow(CircleCI::CLI::Response::Build).to receive(:all) { [build] }
  end

  describe '#update' do
    subject { CircleCI::CLI::Command::BuildRepository.new(build.username, build.reponame).update }

    it { is_expected.to match_array [build] }

    it 'updates builds from the branch endpoint when a branch is specified' do
      expect(CircleCI::CLI::Response::Build).to receive(:branch)
        .with(build.username, build.reponame, 'master')
        .twice
        .and_return([build])

      repository = described_class.new(build.username, build.reponame, branch: 'master')

      expect(repository.update).to match_array([build])
    end

    it 'encodes the branch at startup and on refresh while matching the original name' do
      http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http)
      allow(http).to receive(:start).and_yield(http)
      allow_any_instance_of(CircleCi::Project).to receive(:recent_builds_branch).and_call_original
      path = "/api/v1.1/project/github/#{build.username}/#{build.reponame}/tree/release%231"
      payload = build_hash.merge('branch' => 'release#1', 'build_num' => 1235, 'status' => 'running')
      response = instance_double(Net::HTTPOK, code: '200', body: JSON.generate([payload]))
      expect(http).to receive(:request).with(having_attributes(uri: having_attributes(path: path)), nil)
                                       .twice.and_return(response)

      repository = described_class.new(build.username, build.reponame, branch: 'release#1')
      matching_build = having_attributes(branch: 'release#1', build_number: 1235)
      expect(repository.builds_to_show).to contain_exactly(matching_build)
      expect(repository.update).to contain_exactly(matching_build)
    end

    it 'bounds retained builds and shown IDs as a fixed-size window advances' do
      repository = described_class.new(build.username, build.reponame)
      repository.watch(build.build_number)
      pending = finished_build(1)
      window = [pending, finished_build(2), finished_build(3)]
      allow(CircleCI::CLI::Response::Build).to receive(:all) { window }
      repository.update
      [2, 3].each { |number| repository.mark_as_shown(number) }

      (4..113).each do |number|
        window = window.drop(1) + [finished_build(number)]

        expect(repository.update).to match_array(window + [build, pending])
        expect(repository.builds_to_show.map(&:build_number)).to eq([pending.build_number, number])
        repository.mark_as_shown(number)
        expect(repository.instance_variable_get(:@build_numbers_shown).size)
          .to be <= window.size + described_class::EVICTED_SHOWN_LIMIT
      end

      expect(repository.build_for(build.build_number)).to eq(build)
      repository.mark_as_shown(pending.build_number)
      expect(repository.build_for(pending.build_number)).to be_nil
    end

    it 'retains a watched completion until it is acknowledged after leaving the window' do
      repository = described_class.new(build.username, build.reponame)
      repository.watch(build.build_number)
      completed = finished_build(build.build_number)
      allow(CircleCI::CLI::Response::Build).to receive(:all).and_return([completed], [])

      repository.update
      repository.update

      expect(repository.build_for(build.build_number)).to eq(completed)
      expect(repository.builds_to_show).to be_empty
      repository.mark_as_shown(build.build_number)
      expect(repository.build_for(build.build_number)).to be_nil
    end

    it 'suppresses an evicted build completed via the detail endpoint when it reappears' do
      completed = finished_build(build.build_number)
      newly_completed = finished_build(build.build_number + 1)
      allow(CircleCI::CLI::Response::Build).to receive(:all)
        .and_return([build], [], [completed, newly_completed])
      allow(CircleCI::CLI::Response::Build).to receive(:get)
        .with(build.username, build.reponame, build.build_number).and_return(completed)
      repository = described_class.new(build.username, build.reponame)

      repository.update
      repository.refresh_evicted_builds
      expect(repository.builds_to_show).to eq([completed])
      repository.mark_as_shown(completed.build_number)
      expect(repository.build_for(completed.build_number)).to be_nil

      repository.update
      expect(repository.builds_to_show).to eq([newly_completed])
    end

    it 'forgets the oldest off-window acknowledgment when the history fills' do
      stub_const("#{described_class}::EVICTED_SHOWN_LIMIT", 2)
      oldest, middle, latest = [1, 2, 3].map { |number| finished_build(number) }
      allow(CircleCI::CLI::Response::Build).to receive(:all)
        .and_return([oldest], [middle], [latest], [], [oldest, middle, latest])
      repository = described_class.new(build.username, build.reponame)

      [middle, latest].each do |completed|
        repository.update
        expect(repository.builds_to_show).to eq([completed])
        repository.mark_as_shown(completed.build_number)
      end
      repository.update
      repository.update

      expect(repository.builds_to_show).to eq([oldest])
    end
  end

  describe '#mark_as_shown' do
    it 'suppresses a shown build across successive responses' do
      repository = described_class.new(build.username, build.reponame)
      completed = finished_build(build.build_number)
      allow(CircleCI::CLI::Response::Build).to receive(:all).and_return([completed])
      repository.update
      expect(repository.builds_to_show).to eq([completed])
      repository.mark_as_shown(completed.build_number)

      2.times do
        repository.update
        expect(repository.builds_to_show).to be_empty
      end
    end
  end

  describe '#builds_to_show' do
    subject { CircleCI::CLI::Command::BuildRepository.new(build.username, build.reponame).builds_to_show }

    it { is_expected.to match_array [build] }
  end

  describe '#refresh_evicted_builds' do
    let(:repository) { described_class.new(build.username, build.reponame) }

    before do
      allow(CircleCI::CLI::Response::Build).to receive(:all).and_return([build], [])
      repository.update
    end

    it 'throttles re-fetching an evicted-pending build to the refresh interval' do
      calls = 0
      fetch_detail = lambda do |_username, _reponame, _number|
        calls += 1
        build
      end

      (described_class::EVICTED_REFRESH_INTERVAL + 1).times { repository.refresh_evicted_builds(&fetch_detail) }

      expect(calls).to eq(2)
    end

    it 'retries on the very next tick after a transient failure instead of waiting out the interval' do
      calls = 0
      fetch_detail = lambda do |_username, _reponame, _number|
        calls += 1
        calls == 1 ? nil : build
      end

      2.times { repository.refresh_evicted_builds(&fetch_detail) }

      expect(calls).to eq(2)
    end

    it 'returns the cached detail while the build is still within the refresh interval' do
      fetch_detail = ->(_username, _reponame, _number) { build }

      first = repository.refresh_evicted_builds(&fetch_detail)
      second = repository.refresh_evicted_builds(&fetch_detail)

      expect(first).to eq({ build.build_number => build })
      expect(second).to eq({ build.build_number => build })
    end
  end

  describe '#build_for' do
    subject do
      CircleCI::CLI::Command::BuildRepository.new(build.username, build.reponame).build_for(build.build_number)
    end

    it { is_expected.to eq build }
  end

  def finished_build(number)
    CircleCI::CLI::Response::Build.new('build_num' => number, 'status' => 'success')
  end
end
