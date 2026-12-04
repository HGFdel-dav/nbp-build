#import "MGBGeckoBridge.h"
#import "MGBGPUActivity.h"
#import <dlfcn.h>
// Fixed Reynard ExtensionBridge selector, confined to the actual self-owned data
// connection passed by MGBTransportLease. Never called on system auxiliary XPC.
@interface NSXPCConnection (MGBRawSPI)
- (xpc_connection_t)_xpcConnection;
@end
@interface MGBEngineHandle : NSObject<MGBEngineProcessHandle>
- (instancetype)initWithOwner:(MGBRequestOwner *)owner connection:(xpc_connection_t)connection data:(NSXPCConnection *)data foreground:(BOOL)foreground;
@end
@implementation MGBEngineHandle {
 NSLock *_lock;MGBRequestOwner *_owner;xpc_connection_t _raw;BOOL _closed;
 NSXPCConnection *_data;MGBGPUActivity *_gpu;
}
- (instancetype)initWithOwner:(MGBRequestOwner *)owner connection:(xpc_connection_t)connection data:(NSXPCConnection *)data foreground:(BOOL)foreground {
 if(!(self=[super init]))return nil;
 _lock=[NSLock new];_owner=owner;_raw=connection;_data=data;
 __weak MGBEngineHandle *weak=self;
 // Register owner termination only after all handle resources are initialized.
 if(foreground){
  using SceneQuery=BOOL (*)(void);
  SceneQuery query=reinterpret_cast<SceneQuery>(dlsym(RTLD_DEFAULT,"MinisGeckoHasForegroundScene"));
  __weak MGBRequestOwner *request=owner;
  BOOL (^scene)(void)=query?^BOOL{return query();}:nil;
  _gpu=[[MGBGPUActivity alloc]initWithConnection:data stillCurrent:^BOOL(NSXPCConnection *c){return [request ownsLiveDataConnection:c];} foreground:scene changed:^(NSString *state){(void)state;}];
  [_gpu start];
 }
 [owner setTerminationObserver:^{[weak invalidate];}];
 return self;
}
- (xpc_connection_t)copyDataConnection {
 [_lock lock];xpc_connection_t result=_closed?nil:_raw;MGBRequestOwner *owner=_owner;NSXPCConnection *data=_data;[_lock unlock];
 return result && [owner ownsLiveDataConnection:data] ? result : nil; // copy-family owned return to MRC XUL
}
- (void)invalidate {
 [_lock lock];if(_closed){[_lock unlock];return;}_closed=YES;MGBRequestOwner *owner=_owner;MGBGPUActivity *gpu=_gpu;_owner=nil;_raw=nil;_data=nil;_gpu=nil;[_lock unlock];[gpu close];[owner cancel];
}
- (void)dealloc {[_gpu close];[_owner cancel];}
@end
void MGBStartGeckoProcess(BOOL foreground,void (^completion)(id<MGBEngineProcessHandle>,NSError *)) {
 MGBRequestOwner *owner=[MGBRequestOwner new];
 if(!owner){completion(nil,[NSError errorWithDomain:@"Minis.Gecko" code:1 userInfo:nil]);return;}
 [owner startWithCompletion:^(MGBRequestOwner *ready,NSError *error){
  if(error || !ready){completion(nil,error);return;}
  __block MGBEngineHandle *handle=nil;
  [ready withUsableData:^(NSXPCConnection *data){
   if(![data respondsToSelector:@selector(_xpcConnection)])return;
   xpc_connection_t raw=[data _xpcConnection];
   if(raw)handle=[[MGBEngineHandle alloc]initWithOwner:ready connection:raw data:data foreground:foreground];
  } completion:^(MGBStatus status){
   if(status!=MGBOK || !handle){[ready cancel];completion(nil,[NSError errorWithDomain:@"Minis.Gecko" code:2 userInfo:nil]);return;}
   completion(handle,nil);
  }];
 }];
}
void MGBInstallGeckoChildReceiver(NSXPCConnection *data,id<GeckoProcessExtension> process,id<SwiftGeckoViewRuntime> runtime,void (^installed)(BOOL),MGBTransportTermination ended) {
 if(!NSThread.isMainThread || !data || !process || !runtime || ![data respondsToSelector:@selector(_xpcConnection)]){installed(NO);return;}
 xpc_connection_t raw=[data _xpcConnection];if(!raw){installed(NO);return;}
 // Real XUL export installs its actual handler and forwards terminal events;
 // this API does not activate/resume an already-live Foundation connection.
 BOOL ok=MinisGeckoInstallChildReceiver(raw,process,runtime,^{ended(MGBTransportError);});
 installed(ok);
}
