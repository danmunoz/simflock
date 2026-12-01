# Security policy

## Supported versions

simflock is in development. Only the latest commit on `main` receives security fixes.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Report it privately through GitHub's
[private vulnerability reporting](https://github.com/danmunoz/simflock/security/advisories/new)
instead.

Include what you found, how to reproduce it, and what an attacker could do with it. You can expect
a first reply within a week.

## Scope

simflock runs on a developer's Mac with that user's permissions. It runs `simctl` and SimSlim, edits
agent settings files during `setup`, and runs as an agent hook. Problems of particular interest:

- Deleting, erasing or taking over a simulator simflock did not create
- Reading or writing files outside simflock's state folder, its config file and the agent settings
  files that `setup` names
- A hook payload or a project's `.simflock.json` that makes simflock run unintended commands
