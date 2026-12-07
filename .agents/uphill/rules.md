# Rules

Uphill writes these rules from each metric's `description`. Write code that meets them. `uphill` scores each metric against its target, and `uphill --compare HEAD --compact` lists what a change made worse.

## Proxy efficiency

- Reduce the work of serving a request and its owned children.
- Reduce the heap words allocated by request owners.

## Simplicity

- Keep the pure core and request shell small.
- Add a dependency when it removes more complexity than it brings.
- Remove module cycles to keep dependencies easy to follow.
- Keep request shell recompilation fast.
