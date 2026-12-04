#import <Foundation/Foundation.h>
#import "MGBHandshake.h"
NS_ASSUME_NONNULL_BEGIN
@class MGBRequestOwner;
typedef void (^MGBReceiverAdapter)(NSXPCConnection *data,void (^installed)(BOOL),MGBTransportTermination ended);
@protocol MGBSystemControl <MGBTransportControlHost>
- (void)mgbSystemContextReady:(NSUUID *)systemRequest request:(NSUUID *)request nonce:(NSData *)nonce reply:(void (^)(BOOL))reply;
@end
// Kept distinct from the MGB nonce/UUID handshake identity.
@interface MGBHostContext : NSExtensionContext <MGBSystemControl>
- (BOOL)attachOwner:(MGBRequestOwner *)owner systemRequest:(NSUUID *)systemRequest;
@end
@protocol MGBChildControl <NSObject>
- (void)mgbControlAlive:(NSUUID *)systemRequest reply:(void (^)(BOOL))reply;
@end
@interface MGBChildContext : NSExtensionContext <MGBChildControl>
- (void)startReceiver:(MGBReceiverAdapter)installer;
@end
@interface MGBRequestOwner : NSObject
@property(atomic,readonly,strong) MGBHost *handshake;
@property(atomic,readonly,copy,nullable) NSUUID *systemRequest;
@property(atomic,readonly,strong,nullable) MGBHostContext *context;
- (void)startWithCompletion:(void (^)(MGBRequestOwner * _Nullable,NSError * _Nullable))completion;
- (void)cancel;
// Engine/GPU observers receive terminal state once, including an already-ended request.
- (void)setTerminationObserver:(nullable dispatch_block_t)observer;
- (BOOL)ownsLiveDataConnection:(NSXPCConnection *)connection;
- (void)contextConnected:(MGBHostContext *)context connection:(NSXPCConnection *)connection;
- (void)contextEnded:(MGBHostContext *)context;
// Native engine bridge supplies how to copy/retain its raw handle; no private SPI here.
- (void)withUsableData:(void (^)(NSXPCConnection *data))operation completion:(void (^)(MGBStatus))completion;
@end
NS_ASSUME_NONNULL_END
