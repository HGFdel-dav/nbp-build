#pragma once
// Shared integer ABI. Legacy means the approved OLD extension model was selected;
// it is NOT evidence that a new restricted profile was applied or boundary-tested.
typedef enum MGBContentIsolationPolicy {
    MGBContentIsolationUnavailable = 0,
    MGBContentIsolationLegacyExtension = 1,
    MGBContentIsolationRestrictedRevision1 = 2
} MGBContentIsolationPolicy;
#ifdef __OBJC__
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSInteger MGBSelectedContentIsolationPolicy(void);
FOUNDATION_EXPORT NSString *MGBContentIsolationDescription(void);
NS_ASSUME_NONNULL_END
#endif
