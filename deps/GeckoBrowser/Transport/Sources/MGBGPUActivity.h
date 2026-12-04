#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSNotificationName const MGBGPUActivityDidChangeNotification;
// Thread-safe snapshot of all live GPU owners, not the last arbitrary notification.
FOUNDATION_EXPORT NSString *MGBGPUActivitySummary(void);
// Main-App only lifecycle owner. It never resumes or invalidates the data channel.
// The live request predicate and scene query are called outside the close lock.
@interface MGBGPUActivity : NSObject
- (instancetype)initWithConnection:(NSXPCConnection *)data
                      stillCurrent:(BOOL (^)(NSXPCConnection *))stillCurrent
                        foreground:(BOOL (^ _Nullable)(void))foreground
                           changed:(void (^)(NSString *state))changed;
@property(nonatomic,readonly,copy) NSString *state;
- (void)start;
- (void)close;
@end
NS_ASSUME_NONNULL_END
