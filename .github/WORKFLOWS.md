# GitHub Actions Workflows

## Overview

This repository uses GitHub Actions for CI/CD automation. The workflows are designed to be efficient, non-duplicative, and provide comprehensive coverage of testing, releases, and documentation.

## Workflows

### 1. CI (`ci.yml`)
**Triggers:** Push to main, Pull Requests
**Purpose:** Continuous integration for all changes

**Jobs:**
- **format**: Strict Swift format linting (required before merge)
- **macos**: Build debug + release, run tests with network isolation, and compile both
  external-consumer fixtures (`IntegrationPackage` and `TestLibraryUsage`)
- **docs**: Generate DocC with `--warnings-as-errors`, so a broken symbol link fails the PR
  rather than the next release
- **api**: `swift package diagnose-api-breaking-changes v0.18.1 --products SwiftFTR` with
  `--breakage-allowlist-path api-breakage-allowlist.txt`, so any source break the allowlist does
  not name fails the PR. It checks out full history and tags for the baseline. The allowlist
  holds one exact diagnostic per line, as the tool prints it after `💔 `, with no comments.

All four jobs run on GitHub-hosted `macos-15`; `macos`, `docs` and `api` wait for `format`.

**Environment Variables:**
- `PTR_SKIP_STUN=1` - Skip the public-IP integration-test subset using the legacy gate
- `SKIP_NETWORK_TESTS=1` - Skip the remaining live-network tests; CI sets both variables

The test step runs `scripts/offline-test.sh`, which sets both variables and runs the suite inside
a sandbox (`scripts/offline.sb`) that kills the test process on any outbound traffic that is not
loopback.

### 2. Release (`release.yml`)
**Triggers:**
- Automatic: Push tags matching `v*` (e.g., `v0.7.0`)
- Manual: `workflow_dispatch` with a required existing release tag

**Inputs (manual only):**
- `tag` (required): Existing stable semantic-version tag, such as `v0.14.0`

**Jobs:**
- **macos-release**:
  - Require an annotated stable-version tag whose commit is on `main`
  - Build release binary for macOS ARM64
  - Verify the binary's `--version` matches the tag
  - Generate SHA256 checksums
  - Generate SBOM (CycloneDX format)
  - Create build attestations (OIDC provenance)
  - Create GitHub Release with auto-generated notes

**Outputs:**
- `swift-ftr-macos-arm64` - Release binary
- `swift-ftr-macos-arm64.sha256` - Checksum file
- `sbom.cdx.json` - Software Bill of Materials

### 3. Docs (`docs.yml`)
**Triggers:**
- Push to main branch when `Sources/**`, `README.md`, `Package.swift`, `Package.resolved`, `docs.yml` or `docc-generate.yml` change
- Manual: `workflow_dispatch`
- Called by: Other workflows via `workflow_call`

**Purpose:** Generate and deploy DocC documentation to GitHub Pages

**Jobs:**
- **build**: Calls `docc-generate.yml` with domain configuration
- **deploy**: Deploys generated docs to GitHub Pages

**Output:** Documentation hosted at https://swiftftr.networkweather.com

### 4. DocC Generate (`docc-generate.yml`)
**Triggers:** `workflow_call` (reusable workflow)

**Purpose:** Generate DocC documentation (used by docs.yml)

**Inputs:**
- `docs-domain`: Custom domain for documentation (default: `swiftftr.networkweather.com`)

**Features:**
- Generates static DocC site
- Treats documentation warnings as errors
- Creates custom index.html redirect
- Adds CNAME for custom domain
- Adds .nojekyll for GitHub Pages

### 5. Local Integration Tests (`local-integration-tests.yml`)
**Triggers:**
- Manual: `workflow_dispatch`
- Pull Requests: When labeled with `test-integration`

**Purpose:** Run comprehensive integration tests requiring real network access

**Requirements:** Self-hosted runner with labels: `macos`, `traceroute`

**Test Suites:**
- Unit tests (full suite without isolation)
- Real network traces to common destinations
- ASN classification accuracy
- Performance benchmarks
- Concurrent trace stress tests
- External package integration tests
- Code coverage reports

**Note:** These tests DO NOT run on GitHub-hosted runners as they require actual network trace capabilities.

## Workflow Dependencies

```
ci.yml (on push to main and PRs against main)
  └─> format check ─┬─> build → isolated test → release build → external-consumer builds
                    ├─> DocC (warnings as errors)
                    └─> API breaking changes against v0.18.1, with the allowlist

release.yml (on tag push or manual)
  └─> build release → attestations → GitHub Release

docs.yml (on main push or workflow_call)
  └─> docc-generate.yml → GitHub Pages deploy

local-integration-tests.yml (manual or labeled PR)
  └─> comprehensive real-network testing
```

## Best Practices

### For Contributors
1. **Before pushing:** Ensure `swift format lint --strict -r Sources Tests` passes
2. **For PRs:** CI must pass before merge
3. **For integration tests:** Add `test-integration` label to PR if self-hosted runner available

### For Maintainers
1. **Releases:**
   - Tag the reviewed mainline release commit: `git tag -a v0.X.Y <commit> -m "v0.X.Y"`
   - Push only the release tag: `git push origin v0.X.Y`
   - Workflow automatically creates GitHub Release

2. **Manual releases:**
   - Use Actions tab → Release workflow → Run workflow
   - Specify an existing annotated `vX.Y.Z` tag
   - The workflow rejects non-version tags, commits outside `main`, and CLI/tag version mismatches

3. **Documentation:**
   - Automatically rebuilds on main branch changes to the paths listed under Docs above
   - Manual trigger available via Actions tab
   - Custom domain: swiftftr.networkweather.com
