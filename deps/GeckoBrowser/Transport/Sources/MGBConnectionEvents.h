// Stable error relay installed BEFORE the self-owned data connection resumes.
// Both old and new owners use this same object; observing death is sticky.
#import <Foundation/Foundation.h>
#import "MGBHandshakeCore.h"
NS_ASSUME_NONNULL_BEGIN
@interface MGBConnectionEvents : NSObject
@property(nonatomic,weak,readonly) NSXPCConnection *connection;
- (instancetype)initWithConnection:(NSXPCConnection *)connection;
- (MGBStatus)status;
- (void)observe:(MGBStatus)reason;
- (void)setObserver:(nullable void (^)(MGBStatus reason))observer;
@end
NS_ASSUME_NONNULL_END
