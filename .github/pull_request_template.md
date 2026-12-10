## What and why

<!-- What this changes, and the problem it solves. Link the issue if there is one. -->

## Testing

CI runs shellcheck, the build and the docs link check. It can't run the
acceptance suites, so tick what you ran:

- [ ] `sudo make test`
- [ ] `sudo make test-extensions` (bpf datapath or extension changes)
- [ ] `sudo make test-nerdctl` or a Kubernetes cluster (runtime-facing changes)

Kernel and distribution:

## Checklist

- [ ] Docs updated for any change in behaviour or configuration
- [ ] Commit subjects follow Conventional Commits (`feat:`, `fix:`, `docs:`, …)
