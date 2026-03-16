.PHONY: help compile clean test test-quick test-integration test-e2e test-proper test-unique test-load check format format-fix dialyzer xref shell docker-up docker-down docker-logs setup teardown dev reset

# Default target
help:
	@echo "Dram - Erlang Job Queue"
	@echo ""
	@echo "Quick Start:"
	@echo "  make setup            - Complete setup (compile, start DB, run migrations)"
	@echo "  make dev              - Start development environment (DB + Erlang shell)"
	@echo "  make teardown         - Stop everything and clean up"
	@echo "  make reset            - Reset database (drop, recreate, migrate)"
	@echo ""
	@echo "Development:"
	@echo "  make compile          - Compile the project"
	@echo "  make shell            - Start Erlang shell with config"
	@echo "  make clean            - Clean build artifacts"
	@echo ""
	@echo "Testing:"
	@echo "  make test             - Run all tests (automated Docker setup/teardown)"
	@echo "  make test-quick       - Run all tests (requires running PostgreSQL)"
	@echo "  make test-integration - Run integration tests"
	@echo "  make test-e2e         - Run end-to-end tests"
	@echo "  make test-proper      - Run PropEr property-based tests"
	@echo "  make test-unique      - Run unique jobs tests"
	@echo "  make test-load        - Run load/benchmark tests"
	@echo ""
	@echo "Quality Checks:"
	@echo "  make check            - Run all quality checks (format, xref, dialyzer)"
	@echo "  make format           - Check code formatting (erlfmt)"
	@echo "  make format-fix       - Auto-fix code formatting"
	@echo "  make xref             - Run cross-reference analysis"
	@echo "  make dialyzer         - Run type checking"
	@echo ""
	@echo "Docker:"
	@echo "  make docker-up        - Start PostgreSQL via Docker Compose"
	@echo "  make docker-down      - Stop PostgreSQL via Docker Compose"
	@echo "  make docker-logs      - Show PostgreSQL logs"

# Compile the project
compile:
	@echo "==> Compiling dram..."
	@rebar3 compile

# Clean build artifacts
clean:
	@echo "==> Cleaning..."
	@rebar3 clean
	@rm -rf _build

# Quality checks
check: compile format xref dialyzer
	@echo "✓ All quality checks passed!"

format: compile
	@echo "==> Checking code formatting..."
	@rebar3 fmt --check

format-fix:
	@echo "==> Fixing code formatting..."
	@rebar3 fmt --write

xref: compile
	@echo "==> Running cross-reference analysis..."
	@rebar3 xref

dialyzer: compile
	@echo "==> Running dialyzer (type checking)..."
	@rebar3 dialyzer

# Start Erlang shell
shell: compile
	@echo "==> Starting Erlang shell..."
	@rebar3 shell

# Docker Compose commands
docker-up:
	@echo "==> Starting PostgreSQL via Docker Compose..."
	@docker compose up -d --wait
	@echo "==> PostgreSQL is ready!"

docker-down:
	@echo "==> Stopping Docker Compose..."
	@docker compose down

docker-logs:
	@docker compose logs -f postgres

# Run all tests with Docker orchestration
test: docker-up
	@echo "==> Running all tests..."
	@rebar3 eunit || (echo "==> Tests failed, cleaning up..."; $(MAKE) docker-down; exit 1)
	@echo "==> Tests passed, cleaning up..."
	@$(MAKE) docker-down
	@echo "==> All tests completed successfully!"

# Quick test without Docker (assumes PostgreSQL is already running)
test-quick: compile
	@echo "==> Running all tests (PostgreSQL must be running)..."
	@rebar3 eunit

# Run specific test modules (requires PostgreSQL to be running)
test-integration: compile
	@echo "==> Running integration tests..."
	@rebar3 eunit --module=dram_integration_tests

test-e2e: compile
	@echo "==> Running end-to-end tests..."
	@rebar3 eunit --module=dram_e2e_tests

test-proper: compile
	@echo "==> Running PropEr property-based tests..."
	@rebar3 eunit --module=dram_proper_tests

test-unique: compile
	@echo "==> Running unique jobs tests..."
	@rebar3 eunit --module=dram_unique_tests

test-load: compile
	@echo "==> Running load/benchmark tests..."
	@rebar3 eunit --module=dram_load_test

# Environment Setup/Teardown
setup:
	@echo "==> Setting up Dram development environment..."
	@echo "==> 1/3 Compiling project..."
	@rebar3 compile
	@echo "==> 2/3 Starting PostgreSQL..."
	@$(MAKE) docker-up
	@echo "==> 3/3 Running migrations..."
	@rebar3 shell --eval "dram_migrations:up(dram), init:stop()." --apps dram
	@echo ""
	@echo "✓ Setup complete! PostgreSQL is running."
	@echo ""
	@echo "Next steps:"
	@echo "  make dev        - Start development shell"
	@echo "  make test       - Run tests"
	@echo "  make teardown   - Stop everything"
	@echo ""

teardown:
	@echo "==> Tearing down Dram environment..."
	@$(MAKE) docker-down
	@echo "==> Cleaning build artifacts..."
	@rebar3 clean
	@rm -rf _build
	@echo "✓ Teardown complete!"

dev: docker-up compile
	@echo "==> Starting development environment..."
	@echo ""
	@echo "PostgreSQL is running. Starting Erlang shell..."
	@echo ""
	@rebar3 shell

reset: docker-up
	@echo "==> Resetting database..."
	@docker compose exec -T postgres psql -U postgres -c "DROP DATABASE IF EXISTS dram_test;"
	@docker compose exec -T postgres psql -U postgres -c "CREATE DATABASE dram_test;"
	@echo "==> Running migrations..."
	@rebar3 compile
	@rebar3 shell --eval "dram_migrations:up(dram), init:stop()." --apps dram
	@echo "✓ Database reset complete!"
