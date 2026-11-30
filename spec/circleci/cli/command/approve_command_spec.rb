# frozen_string_literal: true

require 'spec_helper'

describe CircleCI::CLI::Runner, 'approve' do
  let(:client) { CircleCI::CLI::Networking::HTTPClient }
  let(:session) { instance_double(client::Session, close: nil) }
  let(:base) { 'https://circleci.com/api/v3' }
  let(:run_id) { '123e4567-e89b-12d3-a456-426614174000' }
  let(:checks_id) { '123e4567-e89b-12d3-a456-426614174001' }
  let(:deploy_id) { '123e4567-e89b-12d3-a456-426614174002' }
  let(:approval_id) { '123e4567-e89b-12d3-a456-426614174003' }
  let(:headers) { { 'Authorization' => 'Bearer test-token' } }

  before do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('CIRCLE_CI_TOKEN', nil).and_return('test-token')
    allow(client::Session).to receive(:new).with(max_retries: 1).and_return(session)
    run = { 'attributes' => { 'created_at' => '2026-01-01T12:00:00Z' },
            'references' => { 'project' => { 'id' => checks_id } } }
    allow(session).to receive(:get_raw).with("#{base}/runs/#{run_id}", headers).and_return(json_response('data' => run))
  end

  def json_response(payload)
    response = Net::HTTPOK.new('1.1', '200', 'OK')
    allow(response).to receive(:body).and_return(JSON.generate(payload))
    response
  end

  def stub_search(*workflows)
    nested = { 'is_truncated' => false, 'items' => workflows, 'total_count' => workflows.length }
    run = { 'id' => run_id, 'attributes' => { 'workflows' => nested } }
    stub_search_page('', json_response('data' => [run], 'page' => { 'next' => nil }))
  end

  def stub_search_page(cursor, response)
    body = {
      scope: { project_ids: [checks_id], from: '2026-01-01T11:59:59Z', to: '2026-01-01T12:00:01Z' },
      filter: '', order_by: '', page: { limit: 20, cursor: }, include: ['workflows.pending_approvals']
    }
    allow(session).to receive(:post_raw).with("#{base}/runs/search", headers, body).and_return(response)
  end

  def workflow(name, *approvals)
    { 'name' => name, 'pending_approvals' => { 'items' => approvals, 'is_truncated' => false,
                                             'total_count' => approvals.length } }
  end

  def approval_job(name, id: approval_id)
    { 'id' => id, 'name' => name }
  end

  def stub_get(path, payload)
    allow(session).to receive(:get_raw).with("#{base}/#{path}", headers).and_return(json_response(payload))
  end

  def stub_post(path, response_class: Net::HTTPNoContent, code: '204', body: nil)
    response = response_class.new('1.1', code, '')
    allow(response).to receive(:body).and_return(body)
    allow(session).to receive(:post_raw).with("#{base}/#{path}", headers).and_return(response)
  end

  it 'lists pending approval entries from the run search without requiring job phases' do
    stub_search(workflow('checks'), workflow('deploy', approval_job('approve')))

    expected = <<~TABLE
      +----------+---------+
      | Workflow | Job     |
      +----------+---------+
      | deploy   | approve |
      +----------+---------+
    TABLE
    expect { described_class.start(['approve', run_id]) }.to output(expected).to_stdout
  end

  it 'reports no pending approval jobs found' do
    stub_search(workflow('checks'), workflow('deploy'))

    expect { described_class.start(['approve', run_id]) }.to output("No pending approval jobs found.\n").to_stdout
  end

  it 'approves the matching job when the requested run is on a later search page' do
    other_run = { 'id' => checks_id }
    stub_search_page('', json_response('data' => [other_run], 'page' => { 'next' => 'next-page' }))
    pending_workflows = { 'is_truncated' => false, 'items' => [workflow('deploy', approval_job('approve'))] }
    run = { 'id' => run_id, 'attributes' => { 'workflows' => pending_workflows } }
    stub_search_page('next-page', json_response('data' => [run], 'page' => { 'next' => nil }))
    stub_post("approvals/#{approval_id}/approve")

    expect { described_class.start(['approve', run_id, '--job', 'approve']) }
      .to output("Approved approve in workflow deploy.\n").to_stdout
    expect(session).to have_received(:post_raw).with("#{base}/approvals/#{approval_id}/approve", headers).once
  end

  it 'reports an error when the run search keeps returning another page' do
    response = json_response('data' => [], 'page' => { 'next' => 'next-page' })
    stub_search_page('', response)
    stub_search_page('next-page', response)
    expect(session).not_to receive(:post_raw).with("#{base}/approvals/#{approval_id}/approve", headers)

    expect do
      expect { described_class.start(['approve', run_id, '--job', 'approve']) }.to raise_error(SystemExit) { |error|
        expect(error.status).to eq(1)
      }
    end.to output("Too many run search pages.\n").to_stderr.and output('').to_stdout
  end

  it 'escapes control characters in the listed workflow and job names' do
    stub_search(workflow("deplo\ry", approval_job("appro\eve")))

    expect { described_class.start(['approve', run_id]) }.to output(/deplo\\x0Dy.*appro\\x1Bve/m).to_stdout
  end

  it 'approves the matching pending job in a separate session after closing the search session' do
    stub_search(workflow('checks'), workflow('deploy', approval_job('approve')))
    approval_session = instance_double(client::Session)
    response = Net::HTTPNoContent.new('1.1', '204', '')
    expect(client::Session).to receive(:new).with(max_retries: 1).ordered.and_return(session)
    expect(session).to receive(:close).ordered
    expect(client::Session).to receive(:new).with(max_retries: 1).ordered.and_return(approval_session)
    expect(approval_session).to receive(:post_raw).with("#{base}/approvals/#{approval_id}/approve", headers)
                                                 .ordered.and_return(response)
    expect(approval_session).to receive(:close).ordered

    expect { described_class.start(['approve', run_id, '--job', 'approve']) }
      .to output("Approved approve in workflow deploy.\n").to_stdout
  end

  it 'escapes control characters in the approval confirmation message' do
    stub_search(workflow('deploy', approval_job("appro\eve")))
    stub_post("approvals/#{approval_id}/approve")

    expect { described_class.start(['approve', run_id, '--job', "appro\eve"]) }
      .to output(/Approved appro\\x1Bve in workflow deploy\./).to_stdout
  end

  it 'reports an error when no pending approval job matches the given name' do
    stub_search(workflow('checks'), workflow('deploy', approval_job('approve')))

    expect do
      expect { described_class.start(['approve', run_id, '--job', 'missing']) }.to raise_error(SystemExit) { |error|
        expect(error.status).not_to be_zero
      }
    end.to output("No pending approval job named \"missing\" found.\n").to_stderr
  end

  it 'reports an error when several pending approval jobs share the given name' do
    stub_search(workflow('checks', approval_job('approve', id: '123e4567-e89b-12d3-a456-426614174004')),
                workflow('deploy', approval_job('approve')))

    expect do
      expect { described_class.start(['approve', run_id, '--job', 'approve']) }.to raise_error(SystemExit) { |error|
        expect(error.status).not_to be_zero
      }
    end.to output("Multiple pending approval jobs named \"approve\" found.\n").to_stderr
    expect(session).not_to have_received(:post_raw).with("#{base}/approvals/#{approval_id}/approve", headers)
  end

  it 'reports a CircleCI API error from the approve request on stderr and exits unsuccessfully' do
    stub_search(workflow('checks'), workflow('deploy', approval_job('approve')))
    stub_post("approvals/#{approval_id}/approve", response_class: Net::HTTPForbidden, code: '403',
              body: '{"error":{"detail":"Approval denied"}}')

    expect do
      expect { described_class.start(['approve', run_id, '--job', 'approve']) }.to raise_error(SystemExit) { |error|
        expect(error.status).not_to be_zero
      }
    end.to output("CircleCI API error (HTTP 403): Approval denied\n").to_stderr
  end

  it 'uses the full workflow jobs when the nested approval list is truncated' do
    deploy = workflow('deploy')
    deploy['pending_approvals']['is_truncated'] = true
    stub_search(deploy)
    stub_get("workflows?filter%5Brun_id%5D=#{run_id}",
             'data' => [{ 'id' => deploy_id, 'attributes' => { 'name' => 'deploy', 'phase' => 'started' } }],
             'page' => { 'next' => nil })
    jobs = [
      { 'id' => approval_id, 'attributes' => { 'name' => 'approve', 'type' => 'approval', 'phase' => 'started' } },
      { 'attributes' => { 'name' => 'queued', 'type' => 'approval', 'phase' => 'queued' } },
      { 'attributes' => { 'name' => 'completed', 'type' => 'approval', 'phase' => 'ended' } },
      { 'attributes' => { 'name' => 'build', 'type' => 'build', 'phase' => 'started' } }
    ]
    stub_get("jobs?filter%5Bworkflow_id%5D=#{deploy_id}", 'data' => jobs)
    stub_post("approvals/#{approval_id}/approve")

    expect { described_class.start(['approve', run_id]) }.to output(/deploy.*approve[^\n]*\n[+][^\n]*\n\z/).to_stdout
    expect { described_class.start(['approve', run_id, '--job', 'approve']) }
      .to output("Approved approve in workflow deploy.\n").to_stdout
  end

  it 'rejects an invalid run ID without prompting for a token or requesting the API' do
    expect(CircleCI::CLI::Command::ApproveCommand).not_to receive(:setup_token)
    expect(client::Session).not_to receive(:new)

    expect do
      expect { described_class.start(%w[approve 123]) }.to raise_error(SystemExit) { |error|
        expect(error.status).to eq(1)
      }
    end.to output("Run ID must be a UUID.\n").to_stderr
  end
end
