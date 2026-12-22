# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.0] - 2026-12-22

Totals now match the ones SimpleCov reports, so they can differ from earlier releases.

### Fixed
- Results with several suites are added up; only the last suite by name was read before
- Code marked with `# :nocov:` or `# simplecov:disable` no longer counts as uncovered
- Tracked files that no suite loaded count as uncovered with SimpleCov 1.x too
- Annotations use the path in the repository, so they attach to the file
- A file or total exactly at the threshold could fail through floating-point error
- Percentages are rounded down, so a failing total never reads as the required one
- A threshold that is not a number is an error; it used to count as 0 and pass
- `on_fail_status: warn` reports warnings instead of errors
- `debug_mode` output shows without step debug logging turned on in the repository
- `update_comment` finds the comment when the pull request has more than 30 comments
- PR comments list at most 100 files, to stay within GitHub's size limit
- File names are escaped in annotations, the job summary and PR comments
- Results from SimpleCov before 0.18 are read
- PR comments work on GitHub Enterprise Server
- README stated a default `minimum_suite_coverage` of 95; it is 0

### Added
- Tests for the coverage script, run in CI and before a release

### Changed
- Releases run only for `vX.Y.Z` tags, and a pre-release or older version no longer moves the major tag

### Removed
- `git` from the Docker image

## [1.0.4] - 2026-06-24

### Changed
- Upgraded Docker base image from `ruby:3.4-alpine` to `ruby:4.0-alpine`

## [1.0.3] - 2026-06-05

### Changed
- Updated documentation and added community health files

## [1.0.2] - 2026-05-17

### Changed
- Upgraded Docker base image from `ruby:3.1-alpine` to `ruby:3.4-alpine`
- Bumped `actions/checkout` to v6 across all workflows
- Bumped `docker/build-push-action` to v7
- Bumped `softprops/action-gh-release` to v3

### Added
- Dedicated `lint` job in CI running a Ruby syntax check (`ruby -c`) before the action self-test
- Pre-release `verify` job (Ruby syntax + Docker build) gating the `release` job
- Automatic release notes generation (`generate_release_notes: true`)
- Major version tag move (e.g. `v1` pointing at latest `v1.x.y`) on release
- Explicit least-privilege `permissions: contents: read` on the test workflow

## [1.0.1] - 2025-04-21

### Added
- Support for updating the PR comment with the latest coverage results
- Updated README

## [1.0.0] - 2025-04-19

### Added
- Initial release
- Support for checking total code coverage
- Support for checking per-file code coverage
- GitHub Actions annotations for better visibility
- File-level error annotations
- GitHub job summary generation
- PR comment feature
- Configurable fail behavior (fail or warn)
