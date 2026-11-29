# frozen_string_literal: true

require 'circleci/cli/command/run_lookup'
require 'time'

module CircleCI
  module CLI
    module Command
      class ApproveCommand < RunLookup
        PendingApproval = Data.define(:workflow_name, :id, :name)

        def self.run(run_id, job: nil)
          raise Thor::Error, 'Run ID must be a UUID.' unless UUID.match?(run_id)

          new(setup_token).approve(run_id, job:)
        end

        def approve(run_id, job:)
          pending = pending_approvals(run_id)
          job ? approve_job(pending, job) : render(pending)
        end

        private

        def pending_approvals(run_id)
          workflows = Networking::HTTPClient::Session.open(max_retries: 1) { search_workflows(_1, run_id) }
          return pending_from_jobs(run_id) unless workflows

          approvals_from_workflows(workflows) || pending_from_jobs(run_id)
        end

        def approvals_from_workflows(workflows)
          return if workflows.fetch('is_truncated')

          items = workflows.fetch('items')
          return if items.any? { |workflow| workflow.dig('pending_approvals', 'is_truncated') }

          items.flat_map do |workflow|
            (workflow.dig('pending_approvals', 'items') || []).map do |job|
              PendingApproval.new(workflow.fetch('name'), job.fetch('id'), job.fetch('name'))
            end
          end
        end

        def search_workflows(session, run_id)
          run = get(session, "runs/#{run_id}").fetch('data')
          search_run(session, run_id, search_body(run))&.dig('attributes', 'workflows')
        end

        def search_run(session, run_id, body)
          MAX_WORKFLOW_PAGES.times do
            result = search_page(session, body)
            match = result.fetch('data').find { |entry| entry.fetch('id').casecmp?(run_id) }
            cursor = result.dig('page', 'next')
            return match if match || !cursor

            body[:page][:cursor] = cursor
          end
          raise Thor::Error, 'Too many run search pages.'
        end

        def search_page(session, body)
          JSON.parse(post(session, 'runs/search', body).body)
        rescue JSON::ParserError
          raise Thor::Error, 'CircleCI API returned invalid JSON.'
        end

        def search_body(run)
          created_at = Time.iso8601(run.fetch('attributes').fetch('created_at')).utc
          {
            scope: { project_ids: [run.fetch('references').fetch('project').fetch('id')],
                     from: (created_at - 1).iso8601, to: (created_at + 1).iso8601 },
            filter: '', order_by: '', page: { limit: 20, cursor: '' }, include: ['workflows.pending_approvals']
          }
        end

        def pending_from_jobs(run_id)
          workflows = Networking::HTTPClient::Session.open(max_retries: 1) { workflows(_1, run_id) }
          active = workflows.reject { |workflow| workflow.fetch('attributes')['phase'] == 'ended' }
          fetch_workflow_jobs(active).flat_map do |workflow_name, jobs|
            jobs.filter_map { |job| pending_approval(workflow_name, job) }
          end
        end

        def pending_approval(workflow_name, job)
          attributes = job.fetch('attributes')
          return unless attributes['type'] == 'approval' && attributes['phase'] == 'started'

          PendingApproval.new(workflow_name, job.fetch('id'), attributes.fetch('name'))
        end

        def approve_job(pending, job)
          approval = matching_approval(pending, job)
          Networking::HTTPClient::Session.open(max_retries: 1) do |session|
            post(session, "approvals/#{approval.id}/approve")
          end
          "Approved #{Printer.escape_controls(job)} in workflow #{Printer.escape_controls(approval.workflow_name)}."
        end

        def matching_approval(pending, job)
          matches = pending.select { |approval| approval.name == job }
          raise Thor::Error, "No pending approval job named #{job.inspect} found." if matches.empty?
          raise Thor::Error, "Multiple pending approval jobs named #{job.inspect} found." if matches.size > 1

          matches.first
        end

        def render(pending)
          return 'No pending approval jobs found.' if pending.empty?

          rows = pending.map do |approval|
            [approval.workflow_name, approval.name].map { |cell| Printer.escape_controls(cell) }
          end
          Terminal::Table.new(headings: %w[Workflow Job], rows:).to_s
        end
      end
    end
  end
end
