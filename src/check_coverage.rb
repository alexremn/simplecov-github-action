#!/usr/bin/env ruby
# frozen_string_literal: true

require 'coverage'
require 'json'
require 'pathname'
require 'ripper'
require 'net/http'
require 'uri'

COMMENT_HEADER = '## SimpleCov Coverage Results'
# GitHub rejects comments over 65,536 characters
MAX_FILES_IN_COMMENT = 100
COMMENTS_PER_PAGE = 100

NOCOV_MARKER = /^\s*#\s*:nocov:/
CATEGORY = /line|branch|method/
DIRECTIVE = /#\s*simplecov\s*:\s*(disable|enable)\b(?:\s+(#{CATEGORY}(?:\s*,\s*#{CATEGORY})*)\b)?/

# Printed as ordinary output: `::debug::` lines stay hidden unless the
# repository turns on step debug logging. The runner still obeys `##[command]`
# anywhere in a line, so that is broken up.
def debug(message, debug_mode)
  return unless debug_mode && ['true', 'TRUE', '1'].include?(debug_mode)

  puts "[debug] #{message.gsub(/\s*[\r\n]+\s*/, ' ').gsub('##[', '## [')}"
end

# Escape text for a workflow command, so it cannot end the command early
def escape_data(text)
  text.to_s.gsub('%', '%25').gsub("\r", '%0D').gsub("\n", '%0A')
end

def escape_property(text)
  escape_data(text).gsub(':', '%3A').gsub(',', '%2C')
end

# A file name as a table cell. The code span keeps Markdown, HTML and mentions
# in the name from taking effect.
def table_cell(file_name)
  "`#{file_name.gsub(/[[:cntrl:]`|]/, '?')[0, 300]}`"
end

def parse_threshold(name, value)
  return 0.0 if value.to_s.strip.empty?

  threshold = Float(value.strip.delete_suffix('%'), exception: false)
  return threshold if threshold && (0..100).cover?(threshold)

  puts "::error::`#{name}` must be a number between 0 and 100, got #{escape_data(value)}"
  exit 1
end

# SimpleCov records the runner's absolute paths, while this container sees the
# repository at another mount point. Find the part of the paths to strip: the
# one that makes most of them exist here.
def repository_root(file_paths)
  roots = file_paths.filter_map do |file_path|
    parts = Pathname.new(file_path).each_filename.to_a
    tail = parts.each_index.lazy.map { |i| parts.drop(i).join('/') }.find { |path| File.file?(path) }
    file_path.delete_suffix(tail) if tail
  end
  roots.tally.max_by { |root, count| [count, -root.size] }&.first || ''
end

# Add up line hits. A line that never ran and that some suite marks as not
# counting does not count: SimpleCov 0.x guesses the lines of files a suite did
# not load.
def merge_lines(first, second)
  Array.new([first.size, second.size].max) do |i|
    hits = first[i].to_i + second[i].to_i
    hits unless hits.zero? && (first[i].nil? || second[i].nil?)
  end
end

# Indexes of the lines SimpleCov leaves out because of `# :nocov:` and
# `# simplecov:disable`. The results file does not record them.
def skipped_lines(source_path)
  source = File.read(source_path, encoding: 'UTF-8').scrub
  directives = source.include?('simplecov') ? directives_in(source) : {}
  nocov = disabled = false
  source.lines.each_with_index.filter_map do |line, index|
    nocov = !nocov if line.match?(NOCOV_MARKER)
    mode, on_own_line = directives[index]
    disabled = mode == 'disable' if on_own_line
    index if nocov || disabled || (mode == 'disable' && !on_own_line)
  end
end

# Line index => [mode, whether it stands on its own line]. Reads real comments
# only, so a directive inside a string or heredoc has no effect.
def directives_in(source)
  lines = source.lines
  Ripper.lex(source).each_with_object({}) do |((line_number, column), type, text), found|
    directive = text.match(DIRECTIVE) if type == :on_comment
    next if directive.nil? || (directive[2] && !directive[2].include?('line'))

    before = lines[line_number - 1].byteslice(0, column) + directive.pre_match
    found[line_number - 1] = [directive[1], before.strip.empty?]
  end
end

# Line hits of a file that no suite loaded: zero for every line that counts.
# Nil when the file is missing or does not parse.
def unloaded_lines(source_path)
  Coverage.line_stub(source_path)
rescue SystemCallError, SyntaxError
  nil
end

def github_request(request_class, path, token, body = nil)
  uri = URI.parse("#{ENV['GITHUB_API_URL'] || 'https://api.github.com'}/repos/#{ENV['GITHUB_REPOSITORY']}/#{path}")
  request = request_class.new(uri)
  request['Accept'] = 'application/vnd.github.v3+json'
  request['Authorization'] = "token #{token}"
  if body
    request['Content-Type'] = 'application/json'
    request.body = { body: body }.to_json
  end
  Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == 'https') { |http| http.request(request) }
end

begin
  # Get inputs from environment variables
  coverage_path = ENV['COVERAGE_PATH'] || 'coverage/.resultset.json'
  debug_mode = ENV['DEBUG_MODE']
  on_fail_status = (ENV['ON_FAIL_STATUS'] || 'fail').downcase
  post_comment = ENV['POST_COMMENT']
  update_comment = ENV['UPDATE_COMMENT']
  github_token = ENV['GITHUB_TOKEN']

  debug("Environment variables: #{ENV.keys.select { |k| !k.include?('TOKEN') && !k.include?('SECRET') }.join(', ')}", debug_mode)

  # Validate inputs
  min_suite_coverage = parse_threshold('minimum_suite_coverage', ENV['MINIMUM_SUITE_COVERAGE'])
  min_file_coverage = parse_threshold('minimum_file_coverage', ENV['MINIMUM_FILE_COVERAGE'])

  # Validate debug_mode
  unless ['true', 'false', 'TRUE', 'FALSE', '1', '0', '', nil].include?(debug_mode)
    puts "::warning::`debug_mode` should be 'true' or 'false', got '#{debug_mode}'. Using default (false)."
  end

  # Validate on_fail_status
  unless ['fail', 'warn'].include?(on_fail_status)
    puts "::warning::`on_fail_status` should be 'fail' or 'warn', got '#{on_fail_status}'. Using default (fail)."
    on_fail_status = 'fail'
  end
  failure_level = on_fail_status == 'warn' ? 'warning' : 'error'

  # Validate post_comment
  valid_post_comment_values = ['true', 'TRUE', '1', 'false', 'FALSE', '0', '', nil]
  unless valid_post_comment_values.include?(post_comment)
    puts "::warning::`post_comment` should be 'true' or 'false', got '#{post_comment}'. Using default (false)."
  end

  # Validate update_comment
  valid_update_comment_values = ['true', 'TRUE', '1', 'false', 'FALSE', '0', '', nil]
  unless valid_update_comment_values.include?(update_comment)
    puts "::warning::`update_comment` should be 'true' or 'false', got '#{update_comment}'. Using default (false)."
  end

  # Check if post_comment is enabled but no token provided
  should_post_comment = ['true', 'TRUE', '1'].include?(post_comment)
  should_update_comment = ['true', 'TRUE', '1'].include?(update_comment)
  if should_post_comment && github_token.to_s.strip.empty?
    puts "::warning::`post_comment` is enabled but no `github_token` was provided. Comments won't be posted."
    should_post_comment = false
  end

  debug("Inputs: minimum_suite_coverage=#{min_suite_coverage}, minimum_file_coverage=#{min_file_coverage}", debug_mode)
  debug("Options: on_fail_status=#{on_fail_status}, post_comment=#{should_post_comment}, update_comment=#{should_update_comment}", debug_mode)

  # Check if coverage file exists
  unless File.exist?(coverage_path)
    puts "::error::SimpleCov results file not found at #{coverage_path}"
    exit 1
  end

  # Parse SimpleCov results
  results = JSON.parse(File.read(coverage_path))
  debug("Found results file with #{results.keys.size} results", debug_mode)

  if results.empty?
    puts "::error::SimpleCov results file is empty or invalid"
    exit 1
  end
  
  # Every suite (RSpec, Minitest, a parallel worker) has its own entry
  valid, invalid = results.partition { |_, result| result.is_a?(Hash) && result['coverage'].is_a?(Hash) }
  if valid.empty?
    puts "::error::SimpleCov results file has invalid format"
    exit 1
  end
  invalid.each { |name, _| puts "::warning::Ignoring malformed SimpleCov result '#{escape_data(name)}'" }

  debug("Merging results of: #{valid.map(&:first).join(', ')}", debug_mode)
  coverage_data = {}
  valid.each do |_, result|
    result['coverage'].each do |file_path, coverage|
      # SimpleCov before 0.18 stored the lines without the 'lines' key
      lines = coverage.is_a?(Hash) ? coverage['lines'] : coverage
      next unless lines.is_a?(Array)

      coverage_data[file_path] = coverage_data[file_path] ? merge_lines(coverage_data[file_path], lines) : lines
    end
  end

  # SimpleCov 1.x lists tracked files that were never loaded apart from the coverage
  unloaded_files = valid.flat_map { |_, result| Array(result['tracked_files']) }.uniq - coverage_data.keys
  root = repository_root(coverage_data.keys + unloaded_files)
  unloaded_files.each { |file_path| coverage_data[file_path] = unloaded_lines(file_path.delete_prefix(root)) }
  uncounted = coverage_data.count { |_, lines| lines.nil? }
  coverage_data.compact!
  puts "::warning::#{uncounted} tracked files could not be read, so they are not counted" if uncounted > 0

  total_lines = 0
  covered_lines = 0
  failing_files = []

  # Process each file
  coverage_data.each do |file_path, lines|
    file_name = file_path.delete_prefix(root)
    skipped_lines(file_name).each { |index| lines[index] = nil } if !file_name.start_with?('/') && File.file?(file_name)

    file_lines = lines.compact.size
    file_covered_lines = lines.compact.count { |line| line > 0 }

    # Calculate file coverage more accurately
    if file_lines > 0
      file_coverage = file_covered_lines * 100.0 / file_lines

      debug("File: #{file_name} - Coverage: #{file_coverage.floor(2)}% (#{file_covered_lines}/#{file_lines} lines)", debug_mode)

      # Strict comparison: file coverage must be >= min_file_coverage
      if file_coverage < min_file_coverage
        failing_files << {
          name: file_name,
          coverage: file_coverage.floor(2),
          lines: file_lines,
          covered: file_covered_lines
        }
      end

      total_lines += file_lines
      covered_lines += file_covered_lines
    end
  end

  # Calculate total coverage with explicit strictness
  total_coverage = total_lines > 0 ? covered_lines * 100.0 / total_lines : 0.0
  debug("Total lines: #{total_lines}, Covered lines: #{covered_lines}", debug_mode)
  debug("Raw total coverage: #{total_coverage}", debug_mode)

  # Round down for display, as SimpleCov does: 99.999% is not 100%
  formatted_total_coverage = total_coverage.floor(2)

  # Strict comparison: total coverage must be >= min_suite_coverage
  total_coverage_passed = total_coverage >= min_suite_coverage

  # Prepare summary data
  summary = []
  summary << COMMENT_HEADER
  summary << ""
  summary << "| Metric | Expected | Actual | Status |"
  summary << "|--------|----------|--------|--------|"
  summary << "| Total Coverage | #{min_suite_coverage}% | #{formatted_total_coverage}% | #{total_coverage_passed ? '✅' : '❌'} |"

  # Create a detailed output for the workflow log
  puts "SimpleCov Coverage Results:"
  puts "- Expected total coverage: #{min_suite_coverage}%"
  puts "- Actual total coverage:   #{formatted_total_coverage}%"

  # Add status for total coverage
  if total_coverage_passed
    puts "::notice::✅ Total coverage meets minimum requirement"
  else
    puts "::#{failure_level}::❌ Total coverage (#{formatted_total_coverage}%) is below the minimum required (#{min_suite_coverage}%)"
  end

  # Annotate files with file-level errors
  if failing_files.any?
    summary << ""
    summary << "## Files Below Minimum Coverage"
    summary << ""
    summary << "| File | Expected | Actual | Missing |"
    summary << "|------|----------|--------|---------|"

    puts "\nFiles below minimum coverage (#{min_file_coverage}%):"

    # Use file-level annotations for each failing file
    sorted_failing_files = failing_files.sort_by { |f| f[:coverage] }

    sorted_failing_files.each do |file|
      missing = (min_file_coverage - file[:coverage]).round(2)
      summary << "| #{table_cell(file[:name])} | #{min_file_coverage}% | #{file[:coverage]}% | #{missing}% |"

      # Create GitHub annotation tied to the specific file
      puts "::#{failure_level} file=#{escape_property(file[:name])},line=1::Coverage #{file[:coverage]}% below threshold #{min_file_coverage}% (missing #{missing}%)"
    end

    puts "::#{failure_level}::#{failing_files.size} files have coverage below the minimum required (#{min_file_coverage}%)"
  else
    summary << ""
    summary << "✅ All files meet the minimum coverage requirement of #{min_file_coverage}%"
    puts "::notice::✅ All files meet the minimum coverage requirement of #{min_file_coverage}%"
  end

  # Write summary to GitHub step summary if available
  if ENV['GITHUB_STEP_SUMMARY']
    File.open(ENV['GITHUB_STEP_SUMMARY'], 'w') do |f|
      f.puts summary.join("\n")
    end
  end

  # Determine overall success/failure
  success = total_coverage_passed && failing_files.empty?

  # Generate markdown for PR comment if enabled
  if should_post_comment
    comment_body = []
    comment_body << COMMENT_HEADER

    if success
      comment_body << "✅ **Coverage check passed successfully!**"
    else
      comment_body << "❌ **Coverage check failed!**"
    end

    comment_body << ""
    comment_body << "| Metric | Expected | Actual | Status |"
    comment_body << "|--------|----------|--------|--------|"
    comment_body << "| Total Coverage | #{min_suite_coverage}% | #{formatted_total_coverage}% | #{total_coverage_passed ? '✅' : '❌'} |"

    if failing_files.any?
      comment_body << ""
      comment_body << "### Files Below Minimum Coverage"
      comment_body << ""
      comment_body << "| File | Expected | Actual | Missing |"
      comment_body << "|------|----------|--------|---------|"

      sorted_failing_files.first(MAX_FILES_IN_COMMENT).each do |file|
        missing = (min_file_coverage - file[:coverage]).round(2)
        comment_body << "| #{table_cell(file[:name])} | #{min_file_coverage}% | #{file[:coverage]}% | #{missing}% |"
      end

      if failing_files.size > MAX_FILES_IN_COMMENT
        comment_body << ""
        comment_body << "…and #{failing_files.size - MAX_FILES_IN_COMMENT} more files, listed in the job summary"
      end
    else
      comment_body << ""
      comment_body << "✅ All files meet the minimum coverage requirement of #{min_file_coverage}%"
    end

    # Post the comment to the PR
    begin
      event_path = ENV['GITHUB_EVENT_PATH']
      if event_path && File.exist?(event_path)
        event_data = JSON.parse(File.read(event_path))

        # Only proceed if this is a PR
        if event_data['pull_request']
          pr_number = event_data['pull_request']['number']
          repo = ENV['GITHUB_REPOSITORY']

          if pr_number && repo
            debug("Posting comment to PR ##{pr_number} in repository #{repo}", debug_mode)

            # Find existing comment if update_comment is true
            existing_comment_id = nil
            if should_update_comment
              debug("Looking for existing coverage comment to update", debug_mode)

              page = 1
              loop do
                comments_response = github_request(
                  Net::HTTP::Get, "issues/#{pr_number}/comments?per_page=#{COMMENTS_PER_PAGE}&page=#{page}", github_token
                )
                unless comments_response.is_a?(Net::HTTPSuccess)
                  puts "::warning::Failed to fetch existing comments. Response: #{comments_response.code} #{comments_response.message}"
                  debug("Response body: #{comments_response.body}", debug_mode)
                  break
                end

                comments = JSON.parse(comments_response.body)
                existing_comment = comments.find { |comment| comment['body']&.start_with?(COMMENT_HEADER) }
                if existing_comment
                  existing_comment_id = existing_comment['id']
                  debug("Found existing comment ID: #{existing_comment_id}", debug_mode)
                end
                break if existing_comment || comments.size < COMMENTS_PER_PAGE

                page += 1
              end
            end

            # Create or update comment
            if existing_comment_id && should_update_comment
              # Update existing comment
              response = github_request(
                Net::HTTP::Patch, "issues/comments/#{existing_comment_id}", github_token, comment_body.join("\n")
              )

              if response.is_a?(Net::HTTPSuccess)
                puts "::notice::Successfully updated coverage results in existing comment"
              else
                puts "::warning::Failed to update comment. Response: #{response.code} #{response.message}"
                debug("Response body: #{response.body}", debug_mode)
              end
            else
              # Create new comment
              response = github_request(
                Net::HTTP::Post, "issues/#{pr_number}/comments", github_token, comment_body.join("\n")
              )

              if response.is_a?(Net::HTTPSuccess)
                puts "::notice::Successfully posted coverage results as a comment on PR ##{pr_number}"
              else
                puts "::warning::Failed to post comment to PR. Response: #{response.code} #{response.message}"
                debug("Response body: #{response.body}", debug_mode)
              end
            end
          else
            puts "::warning::Could not determine PR number or repository from event data"
          end
        else
          puts "::notice::Not a pull request - skipping comment"
        end
      else
        puts "::warning::Could not find GITHUB_EVENT_PATH or file does not exist"
      end
    rescue => e
      puts "::warning::Error posting comment to PR: #{escape_data(e.message)}"
      debug(e.backtrace.join("\n"), debug_mode)
    end
  end

  if success
    puts "::notice::✅ Code coverage check passed successfully! Total coverage: #{formatted_total_coverage}%"
  else
    puts "::#{failure_level}::❌ Code coverage check failed! Total coverage: #{formatted_total_coverage}%"

    # Only exit with error code if on_fail_status is 'fail'
    if on_fail_status == 'fail'
      exit 1  # Explicitly fail the job if requirements aren't met
    else
      puts "::warning::Coverage requirements not met, but continuing due to on_fail_status=warn"
    end
  end

rescue JSON::ParserError
  # The parser's message quotes the file, which may not be a results file at all
  puts "::error::SimpleCov results file is not valid JSON"
  exit 1
rescue => e
  puts "::error::Error processing SimpleCov results: #{escape_data(e.message)}"
  puts e.backtrace
  exit 1
end
