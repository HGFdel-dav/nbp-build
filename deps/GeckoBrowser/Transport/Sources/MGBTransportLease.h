#import <Foundation/Foundation.h>
#import "MGBHandshakeCore.h"
NS_ASSUME_NONNULL_BEGIN
@class MGBTransportLease;
typedef void (^MGBTransportCompletion)(MGBTransportLease * _Nullable lease,MGBStatus status);
typedef void (^MGBTransportTermination)(MGBStatus reason);
// Local trusted adapter only. Call installed(YES) AFTER receiver installation.
// Report ALL later raw/receiver termination through ended. Do not retain the
// borrowed system auxiliary channel or attempt to resume this already-live data channel.
typedef void (^MGBReceiverInstaller)(NSXPCConnection *dataConnection,
                                    void (^installed)(BOOL success),
                                    MGBTransportTermination ended);
@interface MGBTransportLease : NSObject
@property(nonatomic,readonly,getter=isReady) BOOL ready;
// No operation is handed a connection until peer-receiver confirmation is complete.
// Operation is claimed on the supplied queue, outside internal locks. Do not retain
// dataConnection beyond this operation or invalidate/resume it; retain the lease.
// A close concurrent with a claimed operation may invalidate it; queued work is refused.
- (void)performDataOperationOnQueue:(dispatch_queue_t)queue
                        operation:(void (^)(NSXPCConnection *dataConnection))operation
                       completion:(void (^)(MGBStatus status))completion;
- (void)close;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
