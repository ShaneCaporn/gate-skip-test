# Dual-subscription pipeline demo

One pipeline for every branch:
- `develop` merge -> QA (current subscription)
- `releases/*` merge -> UAT -> Production, gated (current subscription)
- `users/*` manual run -> Development
- `features/new-sub/*` merge -> build only (new subscription)
- `features/new-sub/*` manual run -> deploy/skip dropdowns for QA / UAT / Production (new subscription, UAT/Prod gated)

The dropdowns exist only in the `features/new-sub/*` copy of the workflow.
