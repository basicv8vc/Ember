# Kairo

Personal Agent Platform built on an experience-first, device-powered V2 Cloudflare-native runtime and native iOS client.

> **Naming note:** Kairo was formerly named **Ember** (rebranded in PR #333). Internal workspace package scopes (`@ember/*`), Xcode targets (`Ember.xcodeproj`, `EmberApp`), and historical design/acceptance documents retain the `ember` identifier for compatibility.

## Overview

Kairo gives each user a logically long-lived personal AI agent with durable conversation, personal memory, proactive schedules, cloud sandboxes, and device-powered execution:

- **Cloud control plane (`apps/api`, `packages/runtime-v2`)**: Cloudflare Workers + Durable Objects (SQLite), R2 artifacts, durable task identity, leases, fencing, idempotency, cancellation, and budget safety.
- **Native iOS client (`apps/ios`)**: SwiftUI app with streaming conversation, voice I/O, encrypted cold-launch snapshot cache, personal memory, proactive schedules, task inbox/details, and local device execution.
- **Model & execution adapters (`packages/model-gateway`, `packages/sandbox-daytona`)**: Multi-provider LLM gateway, web search, and Daytona sandbox execution.

For architecture and active product scope, see:

- [ADR-0006 — Experience-first, Device-powered Runtime V2](docs/adr/0006-experience-first-device-powered-runtime-v2.md)
- [Product Alpha Roadmap](docs/product/PRODUCT-ALPHA-ROADMAP.md)
- [Agent Development Instructions](AGENTS.md)

## Repository layout

```text
Kairo/
  apps/
    api/                  # Cloudflare Worker Edge API + local V2 runtime entrypoints
    benchmark/            # Local runtime benchmark CLI
    ios/                  # Native iOS app (Ember.xcodeproj / EmberApp / tests)
  packages/
    domain/               # @ember/domain — pure domain types, state machines, errors
    contracts/            # @ember/contracts — Zod schemas, DTOs, port interfaces
    runtime-v2/           # @ember/runtime-v2 — Durable Object Agent Head, recovery, outbox, schedules
    model-gateway/        # @ember/model-gateway — LLM providers and prompt context
    sandbox-daytona/      # @ember/sandbox-daytona — Daytona sandbox adapter
  infra/
    cloudflare/           # Cloudflare V2 staging configuration & preflight scripts
  tests/
    unit/                 # Unit tests (Vitest)
    integration/          # Integration tests (Vitest)
  docs/                   # ADRs, architecture specs, product roadmaps, acceptance evidence
```

## Prerequisites

- **Node.js**: `>=24.0.0 <25` (pinned via `.nvmrc`)
- **pnpm**: `12.15.0` (declared via `packageManager` in `package.json`)
- **Xcode**: Required for building and testing `apps/ios/Ember.xcodeproj`

## Quick start

```bash
# Clone the repository
git clone https://github.com/basicv8vc/Kairo.git
cd Kairo

# Install dependencies
pnpm install --frozen-lockfile

# Run the local V2 Cloudflare Worker dev server
pnpm run dev:v2:local
```

## Common commands

| Command                        | Purpose                                                   |
| ------------------------------ | --------------------------------------------------------- |
| `pnpm run dev:v2:local`        | Start local V2 Cloudflare Worker runtime (`wrangler dev`) |
| `pnpm run build`               | TypeScript project-reference build (`tsc -b`)             |
| `pnpm run typecheck`           | Typecheck workspace (`tsc -p tsconfig.json`)              |
| `pnpm run lint`                | Run ESLint across the repository                          |
| `pnpm run format:check`        | Check Prettier formatting                                 |
| `pnpm run test:unit`           | Run unit test suite (Vitest)                              |
| `pnpm run test:integration`    | Run integration test suite (Vitest)                       |
| `pnpm run build:v2:staging`    | Dry-run Cloudflare V2 staging Worker bundle               |
| `pnpm run bench:local`         | Run local benchmark CLI                                   |

## License

See [LICENSE](LICENSE).
