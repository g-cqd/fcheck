# Configuration

fcheck reads `.fcheck.json`, or a `"fcheck"` section of the shared `.swift-analyzers.json`
([how files are found and merged](https://github.com/g-cqd/analyzerkit/blob/main/docs/analyzer-contract.md#configuration)).

```json
{
  "disable": ["lock-gap"],
  "severity": { "reentrancy": "error" },
  "exclude": ["/Generated/"]
}
```

## Suppression

`@fc:` and `@fcheck:` are the same directive:

```swift
// @fc:accept reentrancy -- reason
// @fcheck:accept:this
// @fcheck:accept:next
// @fcheck:disable lock-gap
// @fcheck:enable lock-gap
```
