#!/usr/bin/env python3
"""Narrow ports for actual pinned Gecko errors on iPhoneOS15.5's libc++.
No newer Apple SDK headers, no std namespace polyfill, no cleanup/profiling
removal. Applied only to the private Gecko source checkout before CI build.
"""
from pathlib import Path
import hashlib

ATOMIC_HELPER='''  // Minis iOS15 libc++ port: C++11 double CAS preserves the relaxed atomic
  // accumulation used here without requiring C++20 atomic<double>::fetch_add.
  static void AddRecordedTime(std::atomic<double>& aValue, double aDelta,
                              std::memory_order aOrder) {
    double previous = aValue.load(aOrder);
    while (!aValue.compare_exchange_weak(previous, previous + aDelta,
                                          aOrder, aOrder)) {
    }
  }

'''
LOCATION_HEADER='''// Minis iOS15 libc++ port: retain call-site diagnostics without a C++20
// library header. Compiler builtins capture the caller of current(), including
// when current() is used as ClearOnShutdown's default argument. The object is
// local to this internal header; no additions to namespace std or ABI shims.
#if __has_include(<source_location>)
#  include <source_location>
namespace mozilla { using ShutdownSourceLocation = std::source_location; }
#else
namespace mozilla {
class ShutdownSourceLocation {
 public:
  static constexpr ShutdownSourceLocation current(
      const char* aFile = __builtin_FILE(),
      const char* aFunction = __builtin_FUNCTION(),
      unsigned aLine = __builtin_LINE(),
      unsigned aColumn = __builtin_COLUMN()) noexcept {
    return ShutdownSourceLocation(aFile, aFunction, aLine, aColumn);
  }
  constexpr const char* file_name() const noexcept { return mFile; }
  constexpr const char* function_name() const noexcept { return mFunction; }
  constexpr unsigned line() const noexcept { return mLine; }
  constexpr unsigned column() const noexcept { return mColumn; }
 private:
  constexpr ShutdownSourceLocation(const char* aFile, const char* aFunction,
                                   unsigned aLine, unsigned aColumn) noexcept
      : mFile(aFile), mFunction(aFunction), mLine(aLine), mColumn(aColumn) {}
  const char* mFile;
  const char* mFunction;
  unsigned mLine;
  unsigned mColumn;
};
}
#endif
'''

def adapt_cpp_library(tree: Path):
    perf = tree/'mozglue/misc/PerfStats.h'
    text = perf.read_text()
    old = 'singleton->mRecordedTimes[idx].fetch_add('
    if old in text:
        assert text.count(old) == 3, 'pinned PerfStats accumulation sites changed'
        anchor = '  static PerfStats* GetSingleton() {'
        assert text.count(anchor) == 1
        text = text.replace(old, 'AddRecordedTime(singleton->mRecordedTimes[idx],')
        text = text.replace(anchor, ATOMIC_HELPER + anchor, 1)
        perf.write_text(text)
    else:
        assert ATOMIC_HELPER in text and text.count('AddRecordedTime(singleton->mRecordedTimes[idx],') == 3
    clear = tree/'xpcom/base/ClearOnShutdown.h'
    text = clear.read_text()
    if 'class ShutdownSourceLocation {' not in text:
        assert text.count('#include <source_location>') == 1
        assert 'std::source_location::current()' in text
        # Replace only use sites before adding the feature-test alias above.
        text = text.replace('std::source_location', 'ShutdownSourceLocation')
        text = text.replace('#include <source_location>', LOCATION_HEADER, 1)
        clear.write_text(text)
    else:
        assert LOCATION_HEADER in text
    # SDK15.5 lacks the same header in quota's diagnostic pointer tracker.
    # Keep its three constructor call sites and dangling/stack checks intact;
    # use a distinct internal name so unified C++ units can include both ports.
    quota = tree/'dom/quota/CheckedUnsafePtr.h'
    text = quota.read_text()
    quota_header = LOCATION_HEADER.replace('ShutdownSourceLocation', 'CheckedUnsafePtrSourceLocation').replace(
        "when current() is used as ClearOnShutdown's default argument.",
        "when current() is used as a checked-pointer constructor default.")
    if 'class CheckedUnsafePtrSourceLocation {' not in text:
        assert text.count('#include <source_location>') == 1
        assert text.count('std::source_location') == 6, 'pinned quota call sites changed'
        text = text.replace('std::source_location', 'CheckedUnsafePtrSourceLocation')
        text = text.replace('#include <source_location>', quota_header, 1)
        quota.write_text(text)
    else:
        assert quota_header in text
    return {name: hashlib.sha256((tree/name).read_bytes()).hexdigest() for name in
            ['mozglue/misc/PerfStats.h', 'xpcom/base/ClearOnShutdown.h',
             'dom/quota/CheckedUnsafePtr.h']}
