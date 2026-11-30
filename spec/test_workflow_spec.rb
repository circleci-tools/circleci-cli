# frozen_string_literal: true

require 'yaml'

RSpec.describe 'Test workflow' do
  let(:workflow) { YAML.safe_load_file(File.expand_path('../.github/workflows/test.yml', __dir__)) }

  it 'limits the GitHub token to read-only repository contents' do
    permissions = workflow.fetch('permissions')

    expect(permissions).to eq('contents' => 'read')
    expect(workflow.fetch('jobs').values.map { |job| job.fetch('permissions', permissions) }).to all(eq(permissions))
  end

  it 'disables credential persistence for every checkout step' do
    steps = workflow.fetch('jobs').values.flat_map { |job| job.fetch('steps') }
    checkouts = steps.select { |step| step.fetch('uses', '').start_with?('actions/checkout@') }

    expect(checkouts).not_to be_empty
    expect(checkouts.map { |step| step.dig('with', 'persist-credentials') }).to all(be(false))
  end
end
