# frozen_string_literal: true

require 'bundler'
require 'open3'
require 'rbconfig'
require 'yaml'

RSpec.describe 'Release workflow' do
  let(:workflow) { YAML.safe_load_file(File.expand_path('../.github/workflows/release.yaml', __dir__)) }
  let(:steps) { workflow.fetch('jobs').fetch('push').fetch('steps') }

  it 'pins each publishing action to a full commit SHA' do
    actions = steps.filter_map { |step| step['uses'] }

    expect(actions).not_to be_empty
    expect(actions).to all(match(%r{\A[^/@]+/[^@]+@[0-9a-f]{40}\z}))
  end

  it 'runs only on pushes of version tags' do
    expect(workflow.fetch('on')).to eq('push' => { 'tags' => ['v[0-9]+.[0-9]+.[0-9]+'] })
  end

  it 'requires the tag to match the gem version before publishing' do
    verify_index = steps.index { |step| step['name'] == 'Verify release tag' }
    publish_index = steps.index { |step| step.fetch('uses', '').start_with?('rubygems/release-gem@') }
    expect(verify_index).to be < publish_index

    version = Gem::Specification.load('circleci-cli.gemspec').version
    command = steps.fetch(verify_index).fetch('run')
    _, matching = Open3.capture2e({ 'GITHUB_REF_NAME' => "v#{version}" }, 'bash', '-e', '-c', command)
    output, mismatching = Open3.capture2e({ 'GITHUB_REF_NAME' => "v#{version.bump}.0" }, 'bash', '-e', '-c', command)

    expect(matching).to be_success
    expect(mismatching).not_to be_success
    expect(output).to include("does not match gem version #{version}")
  end
end

RSpec.describe 'Release bundle' do
  it 'accepts the default OpenSSL gem when it is loaded before Bundler' do
    release_ruby = File.read(File.expand_path('../.ruby-version', __dir__)).strip
    skip "Release uses Ruby #{release_ruby}" unless RUBY_VERSION == release_ruby

    script = <<~RUBY_CODE
      default_spec = Gem::Specification.default_stubs.find { |spec| spec.name == 'openssl' }
      loaded_version = Gem.loaded_specs.fetch('openssl').version
      abort 'OpenSSL version differs from the Ruby default' unless loaded_version == default_spec.version
    RUBY_CODE
    output, status = Bundler.with_original_env do
      Open3.capture2e({ 'BUNDLE_FROZEN' => 'true' }, RbConfig.ruby, '-ropenssl', '-rbundler/setup', '-e', script)
    end

    expect(status).to be_success, output
  end

  it 'loads the gem-release bump command through Bundler' do
    output, status = Bundler.with_original_env do
      Open3.capture2e({ 'BUNDLE_FROZEN' => 'true' }, 'bundle', 'exec', 'gem', 'bump', '--help')
    end

    expect(status).to be_success, output
    expect(output).to include('Usage: gem bump', '--version VERSION')
  end
end
