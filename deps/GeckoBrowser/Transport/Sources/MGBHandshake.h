#import <Foundation/Foundation.h>
#import "MGBHandshakeCore.h"
#import "MGBTransportLease.h"
NS_ASSUME_NONNULL_BEGIN
// Direct typed arguments, not a collection payload. Re-derived interface behavior
// must be verified by the Apple native fixture; no runtime compatibility claim.
@protocol MGBAuxiliaryHost <NSObject>
- (void)mgbRequestEndpoint:(NSUUID *)request nonce:(NSData *)nonce
                    reply:(void (^)(NSXPCListenerEndpoint * _Nullable endpoint, NSInteger status))reply;
@end
// Only the existing authenticated auxiliary CONTROL connection carries these.
// Neither this protocol nor its messages are sent over the data connection after installation.
@protocol MGBTransportControlHost <MGBAuxiliaryHost>
- (void)mgbPrepareTransport:(NSUUID *)request nonce:(NSData *)nonce
                     reply:(void (^)(NSData * _Nullable ticket,NSInteger status))reply;
- (void)mgbConfirmTransport:(NSUUID *)request nonce:(NSData *)nonce ticket:(NSData *)ticket
                     reply:(void (^)(NSInteger status))reply;
@end
FOUNDATION_EXPORT NSXPCInterface *MGBTransportControlInterface(void);
@protocol MGBProofHost <NSObject>
- (void)mgbProve:(NSUUID *)request nonce:(NSData *)nonce reply:(void (^)(NSInteger status))reply;
- (void)mgbCommit:(NSUUID *)request nonce:(NSData *)nonce reply:(void (^)(NSInteger status))reply;
@end
FOUNDATION_EXPORT NSXPCInterface *MGBAuxiliaryInterface(void);
FOUNDATION_EXPORT NSXPCInterface *MGBProofInterface(void);
FOUNDATION_EXPORT BOOL MGBDecodeInitialItems(NSArray *items, NSUUID * _Nullable * _Nonnull request,
                                             NSData * _Nullable * _Nonnull nonce);
// Completion is claimed once and delivered on an independent serial callback queue,
// never on the transport queue. Ready means local handshake only, not Gecko startup.
// Caller must not hold a lock required by this callback while waiting on completion.
typedef void (^MGBCompletion)(MGBStatus status);
// One host/request per instance. Context owner must forward calls synchronously
// on the original XPC stack; replies are asynchronous and may wait for binding.
// One matching initial request can wait until the ORIGINAL 8s deadline without
// authenticating its connection. Duplicate requests do not replace it or extend time.
// Caller certifies aux belongs to this SAME request/context; PID alone is NOT certification.
@interface MGBHost : NSObject <MGBAuxiliaryHost, MGBTransportControlHost, NSXPCListenerDelegate, MGBProofHost>
@property(nonatomic,readonly,copy) NSArray<NSExtensionItem *> *initialItems;
- (nullable instancetype)initWithCompletion:(MGBCompletion)completion;
- (BOOL)bindTrustedAuxiliaryConnection:(NSXPCConnection *)connection;
// Opt in BEFORE endpoint request; default legacy mode does not hand off anything.
// Retain the returned lease. Dropping this Host after successful transfer does not
// close the lease, but an explicit cancel still does. Request owners must forward cancel.
- (BOOL)enableTransportHandoffWithCompletion:(MGBTransportCompletion)completion
                                termination:(MGBTransportTermination)termination;
// Called by owner on system context interruption/cancel. Never invalidates the borrowed aux.
- (void)cancel;
@end
@interface MGBClient : NSObject
- (nullable instancetype)initWithInitialItems:(NSArray *)items
                       trustedAuxiliaryConnection:(NSXPCConnection *)connection
                                completion:(MGBCompletion)completion;
// Gets its proxy only from the borrowed, already configured auxiliary connection.
// Does NOT replace that connection's interface/object/handlers or resume it.
- (void)start;
// Valid only after CLIENT handshake completion (actual commit reply received).
// The local installer executes on queue and must acknowledge real receiver installation.
// Control traffic remains on the borrowed auxiliary connection. No private bridge is supplied here.
- (void)handoffOnQueue:(dispatch_queue_t)queue installer:(MGBReceiverInstaller)installer
           completion:(MGBTransportCompletion)completion termination:(MGBTransportTermination)termination;
- (void)cancel;
@end
NS_ASSUME_NONNULL_END
