---
name: Pull Request
about: Submit a pull request to improve the project
title: ''
labels: ''
assignees: ''
---

## Description

A clear and concise description of the changes being introduced and why they are needed. Include any relevant motivation or context.

## Type of Change

Please delete options that are not relevant.

- [ ] **feat** -- A new feature
- [ ] **fix** -- A bug fix
- [ ] **chore** -- Maintenance, dependency updates, build configuration
- [ ] **docs** -- Documentation only changes
- [ ] **refactor** -- A code change that neither fixes a bug nor adds a feature

## How Has This Been Tested?

Please describe the checks you ran to verify your changes.

- [ ] Offline host-script & routing tests pass (`for t in infra/tests/*-test.sh; do bash "$t"; done`)
- [ ] Shell syntax check passes (`bash -n infra/scripts/*.sh infra/firewall/firewall.sh`)
- [ ] Caddyfile validated (`caddy validate --config infra/caddy/Caddyfile.prod --adapter caddyfile`, if modified)
- [ ] Manual verification performed on orangevps (describe below, if applicable)

## Checklist

- [ ] Changes follow repo conventions and scope rules (`CONTRIBUTING.md`)
- [ ] I have performed a self-review of my own changes
- [ ] Updated `infra/tests/caddyfile-routing-test.sh` (and `Verify routes` in `infra-deploy.yml` if applicable) for route changes
- [ ] Updated docs / `CHANGELOG.md` (if applicable)
- [ ] No secrets, tokens, or dead upstreams committed

## Related Issues

Fixes # (issue)

Closes # (issue)

## Screenshots (if applicable)

Add screenshots to help explain your changes.
