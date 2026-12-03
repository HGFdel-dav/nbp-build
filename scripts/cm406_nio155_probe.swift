// Execute unchanged upstream and adapted TinyArray separately on the CI host.
// This is a behavior comparison, not an iPhone/network integration test.
enum ProbeError: Error, Equatable { case expected(Int) }
enum OtherError: Error { case expected }
final class IntCursor {
    let values: [Int]
    var index = 0
    var iterators = 0
    init(_ values: [Int]) { self.values = values }
}
struct OnePassIterator: IteratorProtocol {
    let cursor: IntCursor
    mutating func next() -> Int? {
        guard cursor.index < cursor.values.count else { return nil }
        defer { cursor.index += 1 }
        return cursor.values[cursor.index]
    }
}
struct OnePass: Sequence {
    let cursor: IntCursor
    var underestimatedCount: Int { 0 }
    func makeIterator() -> OnePassIterator {
        cursor.iterators += 1
        precondition(cursor.iterators == 1, "sequence traversed twice")
        return OnePassIterator(cursor: cursor)
    }
}
func check(_ condition: @autoclosure () -> Bool) { precondition(condition()) }
func sendable<T: Sendable>(_ value: T) { _ = value }
for count in 0...18 {
    for extra in 0...6 {
        var expected = Array(0..<count)
        let cursor = IntCursor(expected)
        var actual = _TinyArray(OnePass(cursor: cursor))
        check(Array(actual) == expected)
        check(cursor.iterators == 1)
        actual.append(contentsOf: [Int]())
        let appended = Array(100..<(100 + extra))
        let other = IntCursor(appended)
        actual.append(contentsOf: OnePass(cursor: other))
        expected.append(contentsOf: appended)
        check(Array(actual) == expected)
        check(other.iterators == 1)
        actual.append(-1); expected.append(-1)
        check(actual.startIndex == 0 && actual.endIndex == expected.count)
        for i in actual.indices { check(actual[i] == expected[i]) }
        let removed = actual.remove(at: actual.count / 2)
        check(removed == expected.remove(at: expected.count / 2))
        actual.removeAll { $0.isMultiple(of: 2) }
        expected.removeAll { $0.isMultiple(of: 2) }
        actual.sort(by: >); expected.sort(by: >)
        check(Array(actual) == expected)
        sendable(actual); sendable(actual.makeIterator())
    }
}
for count in 0...8 {
    let results: [Result<Int, ProbeError>] = (0..<count).map { .success($0) }
    let actual: _TinyArray<Int> = try _TinyArray(results)
    check(Array(actual) == Array(0..<count))
    for failure in 0..<count {
        var values = results; values[failure] = .failure(.expected(failure))
        do { let _: _TinyArray<Int> = try _TinyArray(values); preconditionFailure("error swallowed") }
        catch { check(error as? ProbeError == .expected(failure)) }
    }
}
do {
    let _: _TinyArray<Int> = try _TinyArray([Result<Int, OtherError>.failure(.expected)])
    preconditionFailure("alternate error swallowed")
} catch { check(error is OtherError) }
for values in [[Int](), [1], [1, 2, 3, 4]] {
    var actual = _TinyArray(values)
    do { try actual.removeAll { _ in throw ProbeError.expected(10) }; check(values.isEmpty) }
    catch { check(error as? ProbeError == .expected(10)) }
    print("remove-throw", Array(actual))
    do { try actual.sort { _, _ in throw ProbeError.expected(20) }; check(values.count < 2) }
    catch { check(error as? ProbeError == .expected(20)) }
    print("sort-throw", Array(actual))
}
check(_TinyArray<Int>().isEmpty)
check(_TinyArray([1]) == _TinyArray([1]))
check(_TinyArray([1]) != _TinyArray([2]))
check(Set([_TinyArray([1, 2]), _TinyArray([1, 2]), _TinyArray([3])]).count == 2)
print("PASS TinyArray behavior 133 collection combinations; 45 throwing-result cases; error-propagation paths; equality/hash/sendability")
