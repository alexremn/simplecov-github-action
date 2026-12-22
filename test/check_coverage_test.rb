# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'socket'
require 'tmpdir'

# Runs the script the way the action does: a workspace, environment variables,
# and a coverage file holding the runner's absolute paths.
class CheckCoverageTest < Minitest::Test
  parallelize_me!

  SCRIPT = File.expand_path('../src/check_coverage.rb', __dir__)
  RUNNER_ROOT = '/home/runner/work/repo/repo'

  def setup
    @workspace = Dir.mktmpdir
    Dir.mkdir(File.join(@workspace, 'coverage'))
  end

  def teardown
    FileUtils.remove_entry(@workspace)
  end

  def test_adds_up_the_line_hits_of_every_suite
    write_results('Zeta' => { 'a.rb' => [1, 0, nil] }, 'Alpha' => { 'a.rb' => [0, 1, nil], 'b.rb' => [1, 1] })

    output, status = check('MINIMUM_SUITE_COVERAGE' => '100')

    assert status.success?, output
    assert_includes output, 'Actual total coverage:   100.0%'
  end

  # SimpleCov 0.22 guesses the lines of files a suite did not load, and marks
  # some that never count, such as `else`, as uncovered
  def test_trusts_the_suite_that_loaded_a_file_on_which_lines_count
    write_results('Zeta' => { 'a.rb' => [0, 0, 0] }, 'Alpha' => { 'a.rb' => [1, nil, 1] })

    output, = check

    assert_includes output, 'Actual total coverage:   100.0%'
  end

  def test_leaves_out_lines_skipped_with_simplecov_markers
    write_source('a.rb', <<~RUBY)
      covered
      # :nocov:
      skipped
      # :nocov:
      # simplecov:disable
      skipped
      # simplecov:enable
      skipped # simplecov:disable line
      uncovered # simplecov:disable branch
    RUBY
    write_results('RSpec' => { 'a.rb' => [1, nil, 0, nil, nil, 0, nil, 0, 0] })

    output, = check

    assert_includes output, 'Actual total coverage:   50.0%'
  end

  def test_honours_markers_when_the_results_hold_relative_paths
    write_source('a.rb', "covered\n# :nocov:\nskipped\n# :nocov:\n")
    File.write(results_path, { RSpec: { coverage: { 'a.rb' => { lines: [1, nil, 0, nil] } } } }.to_json)

    output, = check

    assert_includes output, 'Actual total coverage:   100.0%'
  end

  def test_ignores_markers_inside_strings
    write_source('a.rb', "covered\ntext = <<~T\n  # simplecov:disable\nT\nuncovered\n")
    write_results('RSpec' => { 'a.rb' => [1, nil, nil, nil, 0] })

    output, = check

    assert_includes output, 'Actual total coverage:   50.0%'
  end

  def test_counts_tracked_files_that_no_suite_loaded
    write_source('a.rb', "covered\n")
    write_source('lib/unloaded.rb', "# comment\ndef unloaded\n  1\nend\n")
    write_results({ 'RSpec' => { 'a.rb' => [1] } }, tracked_files: ["#{RUNNER_ROOT}/lib/unloaded.rb"])

    output, = check('MINIMUM_FILE_COVERAGE' => '90')

    assert_includes output, 'Actual total coverage:   33.33%'
    assert_includes output, '::error file=lib/unloaded.rb,line=1::'
  end

  def test_does_not_mistake_a_missing_file_for_another_with_the_same_name
    write_source('a.rb', "covered\n")
    write_source('config.rb', "# :nocov:\n")
    write_results('RSpec' => { 'gen/config.rb' => [0], 'a.rb' => [1] })

    output, = check('MINIMUM_FILE_COVERAGE' => '90')

    assert_includes output, 'Actual total coverage:   50.0%'
    assert_includes output, '::error file=gen/config.rb,line=1::'
  end

  def test_skips_a_malformed_suite_and_says_so
    File.write(results_path, { junk: { timestamp: 1 }, RSpec: { coverage: { 'a.rb' => { lines: [1] } } } }.to_json)

    output, status = check

    assert status.success?, output
    assert_match(/^::warning::.*junk/, output)
    assert_includes output, 'Actual total coverage:   100.0%'
  end

  def test_file_names_cannot_add_markdown_to_the_summary
    write_results('RSpec' => { "a |\n\n![p](https://x.invalid) @someone `\n<!--" => [0] })
    summary = File.join(@workspace, 'summary.md')

    check('MINIMUM_FILE_COVERAGE' => '90', 'GITHUB_STEP_SUMMARY' => summary)

    row = File.readlines(summary, chomp: true).last
    assert_match(/\A\| `[^`|]*@someone[^`|]*` \| 90.0% \| 0.0% \| 90.0% \|\z/, row)
  end

  def test_debug_output_cannot_carry_a_legacy_workflow_command
    write_results('x ##[add-mask]e' => { 'a.rb' => [1] })

    output, = check('DEBUG_MODE' => 'true')

    refute_includes output, '##['
  end

  def test_never_prints_the_contents_of_a_file_that_is_not_json
    File.write(results_path, 'SECRET=hunter2')

    output, status = check

    refute status.success?
    refute_includes output, 'SECRET'
  end

  def test_reads_results_written_before_simplecov_0_18
    File.write(results_path, { RSpec: { coverage: { "#{RUNNER_ROOT}/a.rb" => [1, 0, nil] } } }.to_json)

    output, = check

    assert_includes output, 'Actual total coverage:   50.0%'
  end

  def test_annotates_a_file_by_its_path_in_the_repository
    write_source('lib/a.rb', "one\ntwo\n")
    write_results('RSpec' => { 'lib/a.rb' => [1, 0] })

    output, status = check('MINIMUM_FILE_COVERAGE' => '90')

    refute status.success?
    assert_includes output, '::error file=lib/a.rb,line=1::Coverage 50.0% below threshold 90.0%'
  end

  def test_escapes_file_names_in_annotations
    write_results('RSpec' => { "a,b\n::error::x.rb" => [0] })

    output, = check('MINIMUM_FILE_COVERAGE' => '90')

    assert_includes output, 'a%2Cb%0A%3A%3Aerror%3A%3Ax.rb,line=1::'
    refute_match(/^::error::x\.rb/, output)
  end

  def test_never_shows_a_failing_total_as_the_required_one
    write_results('RSpec' => { 'a.rb' => [0] + [1] * 19_999 })

    output, status = check('MINIMUM_SUITE_COVERAGE' => '100')

    refute status.success?
    assert_includes output, 'Total coverage (99.99%) is below the minimum required (100.0%)'
  end

  def test_passes_when_coverage_equals_the_threshold
    write_results('RSpec' => { 'a.rb' => [1] * 57 + [0] * 43 })

    output, status = check('MINIMUM_SUITE_COVERAGE' => '57', 'MINIMUM_FILE_COVERAGE' => '57')

    assert status.success?, output
  end

  def test_rejects_a_threshold_that_is_not_a_number
    write_results('RSpec' => { 'a.rb' => [0] })

    output, status = check('MINIMUM_SUITE_COVERAGE' => 'ninety')

    refute status.success?
    assert_includes output, '`minimum_suite_coverage` must be a number between 0 and 100, got ninety'
  end

  def test_accepts_a_threshold_with_a_percent_sign
    write_results('RSpec' => { 'a.rb' => [1, 0] })

    _, status = check('MINIMUM_SUITE_COVERAGE' => '51%')

    refute status.success?
  end

  def test_warn_mode_reports_warnings_instead_of_errors
    write_results('RSpec' => { 'a.rb' => [1, 0] })

    output, status = check('MINIMUM_SUITE_COVERAGE' => '90', 'MINIMUM_FILE_COVERAGE' => '90', 'ON_FAIL_STATUS' => 'warn')

    assert status.success?
    refute_includes output, '::error'
    assert_includes output, '::warning::❌ Total coverage (50.0%)'
  end

  def test_debug_mode_shows_in_the_ordinary_log
    write_results('RSpec' => { 'a.rb' => [1, 0] })

    output, = check('DEBUG_MODE' => 'true')

    assert_match(/^\[debug\] Total lines: 2, Covered lines: 1$/, output)
  end

  def test_updates_its_comment_beyond_the_first_page_of_comments
    others = Array.new(100) { |i| { id: i, body: 'Looks good' } }
    pages = { '1' => others, '2' => [{ id: 777, body: '## SimpleCov Coverage Results' }] }
    write_results('RSpec' => { 'a.rb' => [1] })

    requests = with_github_api(pages) { |env| check(env.merge('UPDATE_COMMENT' => 'true')) }

    assert_equal ['PATCH /repos/me/repo/issues/comments/777'], requests.reject { |r| r[:line].start_with?('GET') }.map { |r| r[:line] }
  end

  def test_comment_stays_within_the_size_github_accepts
    files = Array.new(2000) { |i| ["app/models/some/deeply/nested/module/file_#{i}.rb", [0]] }.to_h
    write_results('RSpec' => files)

    requests = with_github_api({}) { |env| check(env.merge('MINIMUM_FILE_COVERAGE' => '90')) }

    body = JSON.parse(requests.last[:body])['body']
    assert_equal 'POST /repos/me/repo/issues/5/comments', requests.last[:line]
    assert_operator body.size, :<, 65_536
    assert_includes body, '1900 more files'
  end

  private

  def results_path = File.join(@workspace, 'coverage/.resultset.json')

  def write_results(suites, extra = {})
    File.write(results_path, suites.transform_values { |files|
      { coverage: files.to_h { |name, lines| ["#{RUNNER_ROOT}/#{name}", { lines: lines }] }, **extra }
    }.to_json)
  end

  def write_source(name, content)
    path = File.join(@workspace, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def check(env = {})
    Open3.capture2e(env, RbConfig.ruby, SCRIPT, chdir: @workspace)
  end

  # A stand-in for the GitHub API: serves the comment pages, records requests.
  def with_github_api(pages)
    server = TCPServer.new('127.0.0.1', 0)
    requests = []
    thread = Thread.new { loop { serve(server.accept, pages, requests) } }
    event = File.join(@workspace, 'event.json')
    File.write(event, { pull_request: { number: 5 } }.to_json)
    yield('GITHUB_API_URL' => "http://127.0.0.1:#{server.addr[1]}", 'GITHUB_REPOSITORY' => 'me/repo',
          'GITHUB_EVENT_PATH' => event, 'POST_COMMENT' => 'true', 'GITHUB_TOKEN' => 'test')
    refute_empty requests, 'the script sent nothing to GITHUB_API_URL'
    requests
  ensure
    thread&.kill
    server&.close
  end

  def serve(client, pages, requests)
    line = client.gets.split.first(2).join(' ')
    length = 0
    while (header = client.gets.chomp) != ''
      length = header.split(': ').last.to_i if header.downcase.start_with?('content-length:')
    end
    requests << { line: line, body: client.read(length) }
    page = line[/[?&]page=(\d+)/, 1] || '1'
    body = line.start_with?('GET') ? pages.fetch(page, []).to_json : '{}'
    client.write "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
  ensure
    client.close
  end
end
