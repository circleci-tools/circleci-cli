# frozen_string_literal: true

RSpec.shared_context 'tracking log spools' do
  let(:spool_paths) { [] }
  let(:spool_write_positions) { [] }

  def track_log_spool(prefix)
    allow(Tempfile).to receive(:create).and_call_original
    allow(Tempfile).to receive(:create).with(prefix, any_args).and_wrap_original do |create, *args, **options, &use|
      create.call(*args, **options) do |file|
        spool_paths << file.path
        allow(file).to receive(:puts).and_wrap_original do |write, *lines|
          write.call(*lines)
          spool_write_positions << file.pos
        end
        use.call(file)
      end
    end
  end

  def expect_log_spools_removed
    expect(spool_paths).not_to be_empty
    expect(spool_paths.none? { |path| File.exist?(path) }).to be(true)
  end
end
