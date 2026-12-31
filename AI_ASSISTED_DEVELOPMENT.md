# AI-Assisted Development

Antonios Voulvoulis maintains NFTBan and uses ChatGPT and Claude throughout
development. This page explains where those tools contribute to the work and
who makes decisions about the software you install.

## How we use AI

AI assistants help draft code, review changes, design regression tests, compare
documentation with command output and summarise test results. They also help
review the CLI from three perspectives: a new administrator, an administrator
upgrading a server and one returning months later.

## How we check the work

The maintainer reviews and approves changes before merge and is responsible for
release decisions. When reviewing an AI-assisted change, ask what the evidence
actually demonstrates.

- **Code review** can show that a detector exists. A host may still lack the log it needs.
- **A test with sample data** can check how a parser handles that sample. Checking the
  installed package on a named platform is a separate step.
- **A deployment report** should identify the version, what was observed and what
  remains unverified. Keep private operational data out of public examples.

Agreement between assistants does not establish that a test ran. Link the relevant
code, test result or sanitised output when documenting a claim. See the
[architecture and evidence guide](docs/architecture/NFTBAN_ARCHITECTURE_AND_AI_CONTEXT.md)
for examples.

## Authorship and ownership

- AI tools are **not authors, contributors, maintainers, copyright holders, or
  owners** of NFTBan. They hold no rights in the project.
- All copyright in NFTBan is claimed by **Antonios Voulvoulis <contact@nftban.com>** to the
  fullest extent permitted by law.
- NFTBan Core is distributed under the **Mozilla Public License 2.0 (MPL-2.0)**;
  see `LICENSE`. Trademarks and brand assets are governed separately by
  `TRADEMARK.md`.

## Commit metadata policy

- Commit metadata **MUST NOT** credit AI tools as authors. Do not add
  `Co-Authored-By: Claude`, `Co-Authored-By: ChatGPT`, or any equivalent
  AI/`OpenAI`/`Anthropic` co-author trailer to commits going forward.
- Existing `Co-Authored-By` trailers in historical commits are treated as
  **legacy metadata only** and are not authorship or copyright assignments. Git
  history is **not** rewritten to remove them.

### Enforcement of the commit metadata policy

[Pull request #1403](https://github.com/itcmsgr/nftban/pull/1403) introduced
the pull-request check in v1.231.0. Published commits and tags retain their original
metadata: when the check was introduced, 2,734 of 4,219 commits carried an AI co-author
trailer. They are not rewritten.

The [Policy Gates workflow](.github/workflows/ci-architecture.yml) runs the
[trailer check](scripts/ci/check-ai-coauthor-trailers.sh) on incoming commits
from the merge base to the pull request head. It checks Git trailers, so
contributors can discuss their use of AI in ordinary commit text.

The [identity registry](scripts/ci/data/ai-coauthor-trailer-registry.tsv) lists
Claude, ChatGPT, OpenAI and Anthropic. The policy also covers equivalent AI
co-author trailers. Update this document and the registry together when adding
identities. The check allows the GitHub Actions and Dependabot automation accounts.

The [regression tests](cli/lib/nftban/tests/ai_coauthor_trailer_guard_v1231_test.sh)
cover the boundary between incoming and historical commits.

---

Copyright © 2024-2026 Antonios Voulvoulis.
