// Local implementation-only entry points. No private system declarations.
#import "MGBTransportLease.h"
#import "MGBTransportCore.h"
#import "MGBConnectionEvents.h"
NS_ASSUME_NONNULL_BEGIN
@interface MGBTransportLease (OwnerInternal)
// Must be called only on the handshake owner's state queue, with its own data
// connection. Borrowed control is explicitly checked unequal to connection.
- (nullable instancetype)initAdoptingConnection:(NSXPCConnection *)connection
                                         listener:(nullable NSXPCListener *)listener
                                          control:(NSXPCConnection *)control
                                             peer:(MGBPeer)peer
                                             role:(MGBTransportRole)role
                                         deadline:(uint64_t)deadline
                                           events:(MGBConnectionEvents *)events
                                           closed:(MGBTransportTermination)closed;
- (MGBStatus)mgb_status;
- (MGBStatus)mgb_confirmPeerReceiver;
- (void)mgb_installOnQueue:(dispatch_queue_t)queue installer:(MGBReceiverInstaller)installer
                completion:(void (^)(MGBStatus status))completion;
- (void)mgb_closeWithStatus:(MGBStatus)reason;
@end
NS_ASSUME_NONNULL_END
