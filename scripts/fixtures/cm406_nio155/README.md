# SwiftNIO 2.103.0 iOS 15.5 declaration adapter fixtures

These three source files are unmodified files from Apple's SwiftNIO 2.103.0,
commit `21de5f08c1a166a6dd293d0e587ad977bf8dac5d`, directory
`Sources/_NIODataStructures/`. Original notices are preserved; see LICENSE.txt.
Source: https://github.com/apple/swift-nio/tree/21de5f08c1a166a6dd293d0e587ad977bf8dac5d/Sources/_NIODataStructures

They are test fixtures, not a second production copy of the library. The real CI
adapter only accepts the same resolved revision and source hashes. It changes
seven parameter declarations in `_TinyArray.swift` and verifies that reversing
those declarations reproduces the original file byte-for-byte.

Official equivalence rules:
- https://github.com/swiftlang/swift-evolution/blob/main/proposals/0341-opaque-parameters.md
- https://github.com/swiftlang/swift-evolution/blob/main/proposals/0346-light-weight-same-type-syntax.md

The adapter preserves function bodies, attributes, throwing/rethrows behavior,
NIO version, Swift standard library and iOS SDK. Before checkout modification,
CI must reproduce the unmodified module's iOS 15.5 error, typecheck all three
adapted module sources with that SDK, and run the upstream/adapted behavioral
probe on the Mac host. Host behavior checks are not iPhone/network validation.

Local Python tests simulate compiler results and never claim native execution.
Final App compilation and IPA checks remain separate, mandatory steps.
