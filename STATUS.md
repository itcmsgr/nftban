# NFTBan Project Status

This page tells you where to find the current state of the project. It does not
repeat version numbers, so it cannot go out of date when a release is published.

## Published releases

- **Latest published version and its packages:** the
  [GitHub Releases page](https://github.com/itcmsgr/nftban/releases). A version
  is published only when a tag exists and its assets are attached there.
- **What changed in each version:** [CHANGELOG.md](CHANGELOG.md).
- **Version being prepared in this tree:** the `VERSION` file. This is the
  development version; it is not published until it appears on the Releases page.

## Build and CI results

- **Pipeline results for every commit and pull request:** the
  [Actions tab](https://github.com/itcmsgr/nftban/actions).
- **Supply-chain provenance:** SLSA provenance is generated for the standalone
  `nftban-core` binary only, not for the packages.

## Verify an installed host

The CLI reports what NFTBan believes; the kernel shows what is enforced.

```bash
nftban version            # installed version
nftban status             # service and protection state as NFTBan reports it
nft list tables           # the nftban tables loaded in the kernel
```

## Security reports

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.

## History of this file

Until v1.241 this file carried a detailed release-train log. That log is
retired: release history is in [CHANGELOG.md](CHANGELOG.md), and per-release
notes are on the Releases page.
