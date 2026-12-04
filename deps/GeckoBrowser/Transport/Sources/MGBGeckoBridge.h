#import <Foundation/Foundation.h>
#import <xpc/xpc.h>
#import "MGBSystemContext.h"
#import <GeckoView/IOSBootstrap.h>
#import <GeckoView/GeckoViewSwiftSupport.h>
#import "MGBIsolationPolicy.h"
NS_ASSUME_NONNULL_BEGIN
@protocol MGBContentIsolationPolicyProviding <NSObject>
// Returns a named policy, never a fabricated success for restricted revision1.
- (NSInteger)mgbContentIsolationPolicyForVersion:(NSInteger)version NS_SWIFT_NAME(contentIsolationPolicy(version:));
@end
@protocol MGBEngineProcessHandle <NSObject>
- (xpc_connection_t _Nullable)copyDataConnection;
- (void)invalidate;
@end
#ifdef __cplusplus
extern "C" {
#endif
// Exported GeckoView -> XUL local embedding ABI. No remote symbol dispatch.
__attribute__((visibility("default"))) void MGBStartGeckoProcess(BOOL foreground,
 void (^completion)(id<MGBEngineProcessHandle> _Nullable handle,NSError * _Nullable error));
// Used only by the framework's Swift runtime extension, with its real runtime object.
void MGBInstallGeckoChildReceiver(NSXPCConnection *data,id<GeckoProcessExtension> process,
 id<SwiftGeckoViewRuntime> runtime,void (^installed)(BOOL),MGBTransportTermination ended);
#ifdef __cplusplus
}
#endif
NS_ASSUME_NONNULL_END
