# Rules

Uphill writes these rules from each metric's `description`. Write code that meets them. `uphill` scores each metric against its target, and `uphill --compare HEAD --compact` lists what a change made worse.

## Simplicity

- Keep the pure core and request shell small.
- Add a dependency when it removes more complexity than it brings.
- Remove module cycles to keep dependencies easy to follow.
