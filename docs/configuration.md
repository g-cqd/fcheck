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

`proofs` sets up `fcheck proofs`: where the Lean project and the TLA+ modules are, and which statements the code must
cite ([proof citations](proofs.md#configuration)).

`executorTests` declares Boolean protocol requirements whose documentation says they are true exactly when the caller
runs on the conforming value's own executor. A `precondition` or `assert` on one, at the start of a method (directly or
through the functions it calls), confines the method, so `lock-gap` and `reentrancy` do not report it. fcheck infers no
such contract from a name: declare it, citing the documentation that states it.

```json
{
  "executorTests": [
    {
      "protocol": "EventLoop",
      "requirement": "inEventLoop",
      "citation": "https://swiftpackageindex.com/apple/swift-nio/documentation/niocore/eventloop/ineventloop"
    }
  ]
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
