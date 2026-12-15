# P03: Guard R2 release mirror workflow to upstream repository only

## Proposed PR Title
`ci: restrict r2-release workflow to upstream repository`

## Description
`.github/workflows/r2-release.yml` uploads release artifacts to Cloudflare R2 using repository secrets that only exist in `MoyerZhang-Claude/link-downloader`. In any GPL-3.0 fork, creating a GitHub Release triggers this workflow and fails with missing R2 credentials.

This 1-line patch adds `github.repository == 'MoyerZhang-Claude/link-downloader'` to the job `if:` condition, preventing spurious workflow failures across all forks while keeping upstream releases unchanged.
