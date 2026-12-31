# Contributing to Lasso RPC

Thank you for your interest in contributing to Lasso RPC! This document provides guidelines for contributing to the project.

## Development Setup

### Prerequisites

- **Elixir**: 1.18.4 (CI version) (check with `elixir --version`)
- **Erlang/OTP**: 28 (CI version) (check with `erl -version`)
- **Node.js**: 22 (CI version, for JavaScript contract tests)
- **Git**: For version control

### Quick Start

```bash
# Clone the repository
git clone https://github.com/jaxernst/lasso-rpc.git
cd lasso-rpc

# Install dependencies
mix deps.get

# Install and build dashboard assets
mix assets.setup
mix assets.build

# Start the Phoenix server
mix phx.server
```

The application will be available at `http://localhost:4000`.

### Environment Variables

Create a `.env` file for local development (optional; system environment variables take precedence):

Provider credentials are only used when referenced in a configured YAML URL or header, for example `${ALCHEMY_API_KEY}`. The included public providers require no credentials. See [provider configuration](docs/CONFIGURATION.md#provider-credentials).

## Development Workflow

### Running Tests

```bash
# Run unit tests
mix test

# Run specific test file
mix test test/lasso/core/request/request_pipeline_test.exs

# Run with coverage of the root application (the report leaves out lasso_core/ and lasso_shared/)
mix test --cover

# Run local mock-provider integration tests
mix test test/integration/archive_provider_diversity_test.exs --include integration
```

The full CI integration job also uses PostgreSQL 16 and Anvil v1.4.4.
Follow [the test guide](docs/TESTING.md#full-ci-integration-suite) for service setup,
fixture dependencies, and evidence verification. These services are not required
for the default suite or mock-provider integration tests.

With those services running, the full integration suite is:

```bash
mix test --include integration --include publication_db --include anvil
```

### Code Quality Tools

Before submitting a pull request, ensure your code passes all quality checks:

```bash
# Format code
mix format

# Check formatting
mix format --check-formatted

# Run linter
mix credo --strict

# Run static analysis (first run may take a while)
mix dialyzer

# Run the local gate (format, compile, credo, core tests, request cost)
scripts/check

# Run everything CI runs
scripts/check --full
```

### Documentation

- Document public APIs with `@doc` and `@moduledoc`
- Include examples in documentation where helpful
- Update relevant documentation in `docs/` when changing behavior
- Keep README.md up to date with new features

## Standalone Project Requirements

Public documentation must describe functionality implemented in this repository.
Keep private deployment details, internal synchronization notes, and unrelated
vendor tooling out of the source tree. Verify that setup commands work from a
clean checkout, links resolve, and visible controls have working handlers.
Provider credentials must be supplied by the operator through configuration.

## Pull Request Process

### Before Submitting

1. **Create a feature branch** from `main`:
   ```bash
   git checkout -b feature/your-feature-name
   ```

2. **Write tests** for new functionality
   - Unit tests for individual modules
   - Integration tests for request pipeline changes
   - No placeholder tests (`assert true`)

3. **Ensure all tests pass**:
   ```bash
   mix test
   ```

4. **Run code quality checks**:
   ```bash
   mix format --check-formatted
   mix credo --strict
   ```

5. **Update documentation** if needed

6. **Commit your changes** with clear, descriptive messages:
   ```bash
   git commit -m "Add feature: description of what was added"
   ```

### Submitting a Pull Request

1. Push your branch to GitHub:
   ```bash
   git push origin feature/your-feature-name
   ```

2. Open a pull request with:
   - **Clear title** describing the change
   - **Description** explaining what and why
   - **Screenshots** if UI changes are involved
   - **Link to related issues** if applicable

3. Wait for review and address feedback

## Types of Contributions

### Bug Fixes

- Search existing issues before creating a new one
- Include reproduction steps in the issue
- Reference the issue number in your PR

### New Features

- Open an issue to discuss the feature before implementing
- Consider backward compatibility
- Update documentation and examples
- Add comprehensive tests

### Documentation

- Fix typos, improve clarity, add examples
- Keep documentation in sync with code
- Update ARCHITECTURE.md for significant architectural changes

### Performance Improvements

- Include benchmarks showing the improvement
- Ensure no regression in functionality
- Consider the trade-offs

## Testing Requirements

### Unit Tests

- Test individual functions and modules
- Mock external dependencies
- Focus on edge cases and error handling

### Integration Tests

- Test the request pipeline end-to-end
- Test with real or realistic provider responses
- Verify telemetry events are emitted

### Test Guidelines

- Use descriptive test names
- Assert observable outcomes and invariants; use multiple assertions when needed to establish one contract
- Use fixtures for complex test data
- Use `:integration` for hermetic integration tests, `:real_providers` for live upstreams, and `:slow` for expensive tests

Example test structure:
```elixir
describe "function_name/2" do
  test "returns expected value for valid input" do
    assert MyModule.function_name(valid_input) == expected_output
  end

  test "raises error for invalid input" do
    assert_raise ArgumentError, fn ->
      MyModule.function_name(invalid_input)
    end
  end
end
```

## Project Structure

Key directories:
- `lib/lasso/core/` - Core RPC routing and provider management
- `lasso_shared/lib/lasso/` - Runtime modules that need nothing else from the router
- `lib/lasso_web/` - Phoenix web interface and controllers
- `config/` - Application configuration
- `config/profiles/` - Profile-specific chain and provider configs
- `test/` - Test files mirroring `lib/` structure
- `docs/` - Documentation and guides

## License

Unless you explicitly state otherwise, contributions you intentionally submit to this project are licensed under Apache-2.0 on the same terms as the project, consistent with Section 5 of the Apache License 2.0.
