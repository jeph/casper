# Casper End-to-End Tests

Standalone end-to-end tests that boot a fresh ephemeral macOS VM per test via
[Tart](https://tart.run), copy the locally built `Casper.app` into the VM,
complete onboarding and model downloads, dictate synthesized speech into
TextEdit through a zero-dependency virtual microphone, verify the pasted text,
and delete the VM.

## Prerequisites

- Apple Silicon Mac running macOS 13+ with [Tart](https://github.com/openai/tart) (`brew install openai/tools/tart`)
- [`uv`](https://docs.astral.sh/uv/) (no other host dependencies)

## Usage

Build the production app, then run the test (runs headless by default):

```bash
make archive
uv run --directory e2etest pytest
```

Options:

- `--app <path>` — path to a built `Casper.app` (default: `build/Casper.xcarchive/Products/Applications/Casper.app`)
- `--headful` — show the Tart VM window instead of running headless (`--no-graphics`)
- `--base-image <ref>` — override the base OCI image (default: `ghcr.io/cirruslabs/macos-golden-gate-base:latest`)
- `--keep-vm` — keep the ephemeral VM if a test fails for interactive debugging
- `--artifacts-dir <path>` — opt in to saving screenshots and logs on failure (nothing is persisted on disk by default)

Each test clones the base image via APFS copy-on-write and deletes its clone on
teardown, leaving no VM disk usage or test artifacts behind.
