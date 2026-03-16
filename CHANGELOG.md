# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-01-24

### Added
- Initial release of Dram job queue
- PostgreSQL-backed job storage with reliable persistence
- Distributed-safe job claiming using `SELECT FOR UPDATE SKIP LOCKED`
- Multiple queues with independent concurrency limits
- Priority support (0-9, lower = higher priority)
- Scheduled jobs (execute at specific times)
- Automatic retries with exponential backoff
- LISTEN/NOTIFY optimization for instant job execution
- 7-state job lifecycle (scheduled → available → executing → completed/retryable/cancelled/discarded)
- Automatic cleanup of old completed jobs (pruner)
- Unique jobs feature to prevent duplicate job insertion
  - Support for time-based uniqueness periods
  - Configurable state filtering
  - Custom unique keys via worker + args + queue
- PropEr property-based tests for robust testing
- Comprehensive test suite (unit, integration, e2e, property-based)
- Load testing and benchmarking tools
- Docker Compose setup for local development
- Makefile automation for setup, testing, and benchmarking
- Complete API for job management:
  - `dram:insert/2,3` - Insert jobs
  - `dram:cancel/1` - Cancel jobs
  - Queue management (pause/resume)
  - Job status queries

### Performance
- ~1000 jobs/sec throughput on single instance
- Near-instant job execution via LISTEN/NOTIFY (< 1ms latency)
- Horizontal scaling ready for Kubernetes multi-pod deployments
- Configurable dispatch cooldown for resource optimization

### Documentation
- Complete README with quick start guide
- Configuration examples for development and production
- Worker implementation guide
- Kubernetes deployment notes

[Unreleased]: https://github.com/yourusername/dram/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/yourusername/dram/releases/tag/v0.1.0
