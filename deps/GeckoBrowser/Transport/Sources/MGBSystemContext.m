#import "MGBSystemContext.h"
#import <Security/SecRandom.h>
// Private signatures are confined to this translation unit. Source provenance:
// actual15.5 metadata for context getters/callback; fixed R0.23.3 for NSExtension
// start/cancel API. Runtime lookup remains checked, but is not a success claim.
@interface NSExtensionContext (MGBSystemSPI)
- (NSUUID *)_UUID;
- (NSXPCConnection *)_auxiliaryConnection;
- (void)didConnectToVendor:(NSXPCConnection *)connection;
+ (NSXPCInterface *)_extensionAuxiliaryHostProtocol;
+ (NSXPCInterface *)_extensionAuxiliaryVendorProtocol;
@end
@interface NSExtension : NSObject
+ (instancetype)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (NSUUID *)beginExtensionRequestWithInputItems:(NSArray *)items error:(NSError **)error;
- (NSExtensionContext *)_extensionContextForUUID:(NSUUID *)request;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)request;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *))block;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *,NSError *))block;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *,NSArray *))block;
@end
static NSError *MGBSystemError(NSString *reason){return [NSError errorWithDomain:@"Minis.Gecko.Start" code:1 userInfo:@{NSLocalizedDescriptionKey:reason}];}
static NSLock *MGBRegistryLock(void){static NSLock *v;static dispatch_once_t once;dispatch_once(&once,^{v=[NSLock new];});return v;}
static NSMapTable<NSUUID *,MGBRequestOwner *> *MGBRegistry(void){static NSMapTable *v;static dispatch_once_t once;dispatch_once(&once,^{v=[NSMapTable strongToWeakObjectsMapTable];});return v;}
static BOOL MGBInputsMatch(NSExtensionContext *context,NSUUID *request,NSData *nonce){
 NSUUID *actual=nil;NSData *n=nil;
 return MGBDecodeInitialItems(context.inputItems,&actual,&n) && [actual isEqual:request] && n.length==32 && nonce.length==32 && MGBBytesEqual(n.bytes,nonce.bytes,32);
}
@interface MGBRequestOwner ()
@property(atomic,strong) MGBHost *handshake;
@property(atomic,copy) NSUUID *systemRequest;
@property(atomic,strong) MGBHostContext *context;
- (void)awaitContext:(MGBHostContext *)context connection:(NSXPCConnection *)connection systemRequest:(NSUUID *)request reply:(void (^)(BOOL))reply;
- (void)finishError:(NSError *)error;
- (BOOL)verifyContext:(MGBHostContext *)context systemRequest:(NSUUID *)request;
@end
static MGBRequestOwner *MGBFindLocalOwner(NSExtensionContext *ctx,NSUUID *request,NSData *nonce){
 if(!MGBInputsMatch(ctx,request,nonce))return nil;
 NSLock *l=MGBRegistryLock();[l lock];MGBRequestOwner *owner=[MGBRegistry() objectForKey:request];[l unlock];
 NSUUID *expected=nil;NSData *n=nil;
 if(!owner || !MGBDecodeInitialItems(owner.handshake.initialItems,&expected,&n) || ![expected isEqual:request] || !MGBBytesEqual(n.bytes,nonce.bytes,32))return nil;
 return owner;
}
static NSXPCInterface *MGBSystemHostInterface(void){return [NSXPCInterface interfaceWithProtocol:@protocol(MGBSystemControl)];}
@implementation MGBHostContext {
 __weak MGBRequestOwner *_owner;
}
+ (NSXPCInterface *)_extensionAuxiliaryHostProtocol{return MGBSystemHostInterface();}
+ (NSXPCInterface *)_extensionAuxiliaryVendorProtocol{return [NSXPCInterface interfaceWithProtocol:@protocol(MGBChildControl)];}
- (BOOL)attachOwner:(MGBRequestOwner *)owner systemRequest:(NSUUID *)request {
 if(!owner || ![owner verifyContext:self systemRequest:request])return NO;
 @synchronized(self){if(_owner && _owner!=owner)return NO;_owner=owner;}
 NSXPCConnection *c=[self _auxiliaryConnection];if(c)[owner contextConnected:self connection:c];return YES;
}
- (void)didConnectToVendor:(NSXPCConnection *)connection {
 // Real parent implementation called even though this15.5 base body was RET.
 [super didConnectToVendor:connection];
 MGBRequestOwner *owner;@synchronized(self){owner=_owner;}
 if(owner)[owner contextConnected:self connection:connection];
}
- (void)mgbSystemContextReady:(NSUUID *)systemRequest request:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(BOOL))reply {
 NSXPCConnection *caller=NSXPCConnection.currentConnection;
 MGBRequestOwner *owner=MGBFindLocalOwner(self,r,n);
 if(!owner || !caller || ![systemRequest isKindOfClass:NSUUID.class] || ![[self _UUID] isEqual:systemRequest]){reply(NO);return;}
 [owner awaitContext:self connection:caller systemRequest:systemRequest reply:reply];
}
- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSXPCListenerEndpoint *,NSInteger))reply {
 // Forward synchronously while currentConnection still belongs to original XPC call.
 // Lookup cannot authorize a caller: MGBHost only waits until local begin/query verification.
 MGBRequestOwner *owner=MGBFindLocalOwner(self,r,n);
 if(!owner){reply(nil,MGBWrongIdentity);return;}
 [owner.handshake mgbRequestEndpoint:r nonce:n reply:reply];
}
- (void)mgbPrepareTransport:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSData *,NSInteger))reply {
 MGBRequestOwner *owner;@synchronized(self){owner=_owner;}
 if(!owner || owner.context!=self || !MGBInputsMatch(self,r,n)){reply(nil,MGBWrongIdentity);return;}
 [owner.handshake mgbPrepareTransport:r nonce:n reply:reply];
}
- (void)mgbConfirmTransport:(NSUUID *)r nonce:(NSData *)n ticket:(NSData *)ticket reply:(void (^)(NSInteger))reply {
 MGBRequestOwner *owner;@synchronized(self){owner=_owner;}
 if(!owner || owner.context!=self || !MGBInputsMatch(self,r,n)){reply(MGBWrongIdentity);return;}
 [owner.handshake mgbConfirmTransport:r nonce:n ticket:ticket reply:reply];
}
- (void)cancelRequestWithError:(NSError *)error {MGBRequestOwner *owner;@synchronized(self){owner=_owner;}[owner contextEnded:self];[super cancelRequestWithError:error];}
- (void)completeRequestReturningItems:(NSArray *)items completionHandler:(void (^)(BOOL))completion {
 MGBRequestOwner *owner;@synchronized(self){owner=_owner;}[owner contextEnded:self];[super completeRequestReturningItems:items completionHandler:completion];
}
@end

@implementation MGBRequestOwner {
 dispatch_queue_t _queue;
 NSExtension *_extension;
 NSUUID *_localRequest;
 NSData *_nonce;
 NSXPCConnection *_boundControl;
 MGBHostContext *_pendingContext;
 NSXPCConnection *_pendingControl;
 NSUUID *_pendingSystemUUID;
 void (^_contextReply)(BOOL);
 BOOL _contextHelloSeen;
 MGBTransportLease *_lease;
 __weak NSXPCConnection *_engineDataConnection;
 dispatch_block_t _terminationObserver;
 MGBRequestOwner *_startupKeepAlive;
 void (^_completion)(MGBRequestOwner *,NSError *);
 BOOL _started,_stopped,_delivered;
 NSTimeInterval _startDeadline;
}
static const void *MGBOwnerQueueKey=&MGBOwnerQueueKey;
- (instancetype)init {
 if(!(self=[super init]))return nil;
 _queue=dispatch_queue_create("com.openminis.gecko.request-owner",DISPATCH_QUEUE_SERIAL);
 dispatch_queue_set_specific(_queue,MGBOwnerQueueKey,(__bridge void *)self,NULL);
 __weak MGBRequestOwner *weak=self;
 _handshake=[[MGBHost alloc]initWithCompletion:^(MGBStatus status){if(status!=MGBOK)[weak finishError:MGBSystemError(@"Auxiliary handshake failed")];}];
 NSUUID *request=nil;NSData *nonce=nil;
 if(!_handshake || !MGBDecodeInitialItems(_handshake.initialItems,&request,&nonce))return nil;
 _localRequest=request;_nonce=nonce;
 BOOL enabled=[_handshake enableTransportHandoffWithCompletion:^(MGBTransportLease *lease,MGBStatus status){
  MGBRequestOwner *s=weak;if(!s){[lease close];return;}
  dispatch_async(s->_queue,^{
   if(s->_stopped || NSProcessInfo.processInfo.systemUptime>=s->_startDeadline){[lease close];[s finishError:MGBSystemError(@"Start deadline elapsed before delivery")];return;}
   if(status!=MGBOK || !lease.ready){[s finishError:MGBSystemError(@"Child receiver handoff failed")];return;}
   s->_lease=lease;[s deliver:nil];
  });
 } termination:^(MGBStatus reason){(void)reason;[weak finishError:MGBSystemError(@"Web process transport ended")];}];
 if(!enabled)return nil;return self;
}
- (void)serial:(dispatch_block_t)b {if(dispatch_get_specific(MGBOwnerQueueKey)==(__bridge void *)self)b();else dispatch_sync(_queue,b);}
- (void)deliver:(NSError *)error {
 if(_delivered)return;_delivered=YES;void (^done)(MGBRequestOwner *,NSError *)=_completion;_completion=nil;
 _startupKeepAlive=nil;
 if(done)dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{done(error?nil:self,error);});
}
- (BOOL)registerLocal {
 if(!_localRequest)return NO;
 NSLock *l=MGBRegistryLock();[l lock];BOOL available=[MGBRegistry() objectForKey:_localRequest]==nil;
 if(available)[MGBRegistry() setObject:self forKey:_localRequest];[l unlock];return available;
}
- (void)unregisterLocal {
 if(!_localRequest)return;
 NSLock *l=MGBRegistryLock();[l lock];if([MGBRegistry() objectForKey:_localRequest]==self)[MGBRegistry() removeObjectForKey:_localRequest];[l unlock];
}
- (void)systemEnded:(NSUUID *)request error:(NSError *)error {
 dispatch_async(_queue,^{
  if(self->_systemRequest && ![self->_systemRequest isEqual:request])return;
  // This callback is installed on our private NSExtension instance before its
  // only begin call. It is a local system event, never a remotely supplied UUID.
  [self finishError:error?:MGBSystemError(@"System extension request ended")];
 });
}
- (void)startWithCompletion:(void (^)(MGBRequestOwner *,NSError *))completion {
 [self serial:^{
  if(self->_started || self->_stopped || !completion){if(completion)dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{completion(nil,MGBSystemError(@"Duplicate process start"));});return;}
  self->_started=YES;self->_startDeadline=NSProcessInfo.processInfo.systemUptime+24.0;self->_completion=[completion copy];self->_startupKeepAlive=self;
  if(![self registerLocal]){[self finishError:MGBSystemError(@"Duplicate local request identity")];return;}
  __weak MGBRequestOwner *weak=self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,24*NSEC_PER_SEC),self->_queue,^{MGBRequestOwner *s=weak;if(s && !s->_delivered)[s finishError:MGBSystemError(@"Web process start deadline")];});
  // Do not block our cancellation state queue or the UI on the system begin call.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
   NSURL *url=[NSBundle.mainBundle.builtInPlugInsURL URLByAppendingPathComponent:@"Reynard Helper.appex"];
   NSString *identifier=[NSBundle bundleWithURL:url].bundleIdentifier;NSError *error=nil;
   NSExtension *extension=identifier?[NSExtension extensionWithIdentifier:identifier error:&error]:nil;
   if(!extension || ![extension respondsToSelector:@selector(_extensionContextForUUID:)] || ![extension respondsToSelector:@selector(beginExtensionRequestWithInputItems:error:)] || ![extension respondsToSelector:@selector(cancelExtensionRequestWithIdentifier:)] || ![extension respondsToSelector:@selector(setRequestInterruptionBlock:)] || ![extension respondsToSelector:@selector(setRequestCancellationBlock:)] || ![extension respondsToSelector:@selector(setRequestCompletionBlock:)]){[self finishError:error?:MGBSystemError(@"Expected web extension unavailable")];return;}
   __weak MGBRequestOwner *owner=self;
   [extension setRequestInterruptionBlock:^(NSUUID *r){[owner systemEnded:r error:nil];}];
   [extension setRequestCancellationBlock:^(NSUUID *r,NSError *e){[owner systemEnded:r error:e];}];
   [extension setRequestCompletionBlock:^(NSUUID *r,NSArray *items){(void)items;[owner systemEnded:r error:nil];}];
   __block BOOL allowed=NO;
   [self serial:^{if(!self->_stopped){self->_extension=extension;allowed=YES;}}];
   if(!allowed)return;
   NSUUID *request=[extension beginExtensionRequestWithInputItems:self.handshake.initialItems error:&error];
   [self serial:^{
    if(![request isKindOfClass:NSUUID.class]){[self finishError:error?:MGBSystemError(@"System request failed")];return;}
    self.systemRequest=request;
    if(self->_stopped){[extension cancelExtensionRequestWithIdentifier:request];return;}
    NSExtensionContext *context=[extension _extensionContextForUUID:request];
    if(![context isKindOfClass:MGBHostContext.class]){[self finishError:MGBSystemError(@"Unexpected host context class")];return;}
    self.context=(MGBHostContext *)context;
    if(![self.context attachOwner:self systemRequest:request]){[self finishError:MGBSystemError(@"Context ownership mismatch")];return;}
   }];
  });
 }];
}
- (void)finishContextHello:(BOOL)success {
 void (^reply)(BOOL)=_contextReply;_contextReply=nil;_pendingContext=nil;_pendingControl=nil;_pendingSystemUUID=nil;
 if(reply)dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{reply(success);});
}
- (void)tryContextHello {
 if(!_contextReply || _stopped || !self.systemRequest || !self.context || !_boundControl)return;
 BOOL valid=_pendingContext==self.context && _pendingControl==_boundControl && [_pendingSystemUUID isEqual:self.systemRequest] && [self verifyContext:self.context systemRequest:self.systemRequest];
 [self finishContextHello:valid];
 if(!valid)[self finishError:MGBSystemError(@"Early context does not match returned system request")];
}
- (void)awaitContext:(MGBHostContext *)context connection:(NSXPCConnection *)connection systemRequest:(NSUUID *)request reply:(void (^)(BOOL))reply {
 [self serial:^{
  if(self->_stopped || self->_contextHelloSeen){dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{reply(NO);});return;}
  self->_contextHelloSeen=YES;self->_pendingContext=context;self->_pendingControl=connection;self->_pendingSystemUUID=[request copy];self->_contextReply=[reply copy];
  [self tryContextHello];
 }];
}
- (BOOL)verifyContext:(MGBHostContext *)context systemRequest:(NSUUID *)request {
 __block BOOL ok=NO;[self serial:^{
  ok=!self->_stopped && (self->_delivered || NSProcessInfo.processInfo.systemUptime<self->_startDeadline) && self.context==context && [request isEqual:self.systemRequest] &&
    [context respondsToSelector:@selector(_UUID)] && [[context _UUID] isEqual:request] &&
    [self->_extension _extensionContextForUUID:request]==context && MGBInputsMatch(context,self->_localRequest,self->_nonce);
 }];return ok;
}
- (void)contextConnected:(MGBHostContext *)context connection:(NSXPCConnection *)connection {
 // This local system callback may precede begin's returned handle. Only explicit
 // query+attach may authenticate it; a request by itself never binds _aux.
 [self serial:^{
  if(self->_stopped || ![self verifyContext:context systemRequest:self.systemRequest])return;
  if(!connection || connection!=[context _auxiliaryConnection]){[self finishError:MGBSystemError(@"Wrong auxiliary connection")];return;}
  if(self->_boundControl){if(self->_boundControl!=connection)[self finishError:MGBSystemError(@"Auxiliary connection changed")];return;}
  self->_boundControl=connection;
  if(![self.handshake bindTrustedAuxiliaryConnection:connection]){[self finishError:MGBSystemError(@"Auxiliary peer binding failed")];return;}
  [self tryContextHello];
 }];
}
- (void)contextEnded:(MGBHostContext *)context {
 [self serial:^{if(context==self.context)[self finishError:MGBSystemError(@"Web extension context ended")];}];
}
- (void)finishError:(NSError *)error {
 if(!_queue)return;
 [self serial:^{
  if(self->_stopped)return;self->_stopped=YES;
  [self unregisterLocal];[self finishContextHello:NO];[self.handshake cancel];[self->_lease close];self->_lease=nil;
  NSExtension *extension=self->_extension;NSUUID *request=self.systemRequest;
  self->_boundControl=nil;self.context=nil;self->_engineDataConnection=nil;
  dispatch_block_t observer=self->_terminationObserver;self->_terminationObserver=nil;
  if(observer)dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),observer);
  [self deliver:error];
  if(extension && request)dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{[extension cancelExtensionRequestWithIdentifier:request];});
 }];
}
- (void)cancel {[self finishError:MGBSystemError(@"Web process request cancelled")];}
- (void)setTerminationObserver:(dispatch_block_t)observer {
 [self serial:^{
  if(self->_stopped){if(observer)dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),observer);return;}
  self->_terminationObserver=[observer copy];
 }];
}
- (BOOL)ownsLiveDataConnection:(NSXPCConnection *)connection {
 __block BOOL alive=NO;[self serial:^{alive=!self->_stopped && self->_lease.ready && connection && self->_engineDataConnection==connection;}];return alive;
}
- (void)withUsableData:(void (^)(NSXPCConnection *))operation completion:(void (^)(MGBStatus))completion {
 [self serial:^{
  if(self->_stopped || !self->_lease.ready){dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{completion(MGBWrongStage);});return;}
  MGBTransportLease *lease=self->_lease;
  [lease performDataOperationOnQueue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0) operation:^(NSXPCConnection *data){
   __block BOOL allowed=NO;[self serial:^{if(!self->_stopped && self->_lease==lease && lease.ready){self->_engineDataConnection=data;allowed=YES;}}];
   if(allowed)operation(data);
  } completion:completion];
 }];
}
- (void)dealloc {
 [self unregisterLocal];[_handshake cancel];[_lease close];
 NSExtension *extension=_extension;NSUUID *request=_systemRequest;
 if(extension && request)dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{[extension cancelExtensionRequestWithIdentifier:request];});
}
@end

@implementation MGBChildContext {
 dispatch_queue_t _childQueue;
 MGBClient *_client;
 MGBTransportLease *_transport;
 NSXPCConnection *_control;
 NSUUID *_systemIdentity;
 BOOL _childStarted,_childStopped;
 NSTimeInterval _contextDeadline;
}
+ (NSXPCInterface *)_extensionAuxiliaryHostProtocol{return MGBSystemHostInterface();}
+ (NSXPCInterface *)_extensionAuxiliaryVendorProtocol{return [NSXPCInterface interfaceWithProtocol:@protocol(MGBChildControl)];}
- (void)ensureQueue {@synchronized(self){if(!_childQueue)_childQueue=dispatch_queue_create("com.openminis.gecko.child-context",DISPATCH_QUEUE_SERIAL);}}
- (void)failChild:(NSError *)error {
 [self ensureQueue];dispatch_async(_childQueue,^{
  if(self->_childStopped)return;self->_childStopped=YES;[self->_client cancel];[self->_transport close];self->_transport=nil;
  // System retains ownership of aux, we only release our reference.
  self->_control=nil;[super cancelRequestWithError:error];
 });
}
- (void)startReceiver:(MGBReceiverAdapter)installer {
 [self ensureQueue];dispatch_async(_childQueue,^{
  if(self->_childStarted || self->_childStopped || !installer){[self failChild:MGBSystemError(@"Duplicate child request")];return;}
  self->_childStarted=YES;self->_contextDeadline=NSProcessInfo.processInfo.systemUptime+8.0;
  NSUUID *request=nil;NSData *nonce=nil;
  if(!MGBDecodeInitialItems(self.inputItems,&request,&nonce) || ![self respondsToSelector:@selector(_auxiliaryConnection)] || ![self respondsToSelector:@selector(_UUID)]){[self failChild:MGBSystemError(@"Invalid initial extension data")];return;}
  self->_control=[self _auxiliaryConnection];self->_systemIdentity=[self _UUID];
  if(!self->_control || ![self->_systemIdentity isKindOfClass:NSUUID.class]){[self failChild:MGBSystemError(@"Missing system auxiliary connection")];return;}
  __weak MGBChildContext *weak=self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,8*NSEC_PER_SEC),self->_childQueue,^{MGBChildContext *s=weak;if(s && !s->_client)[s failChild:MGBSystemError(@"System context binding deadline")];});
  @try {
   id<MGBSystemControl> proxy=[self->_control remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;[weak failChild:MGBSystemError(@"Auxiliary context query failed")];}];
   [proxy mgbSystemContextReady:self->_systemIdentity request:request nonce:nonce reply:^(BOOL ready){
    MGBChildContext *s=weak;if(!s)return;
    dispatch_async(s->_childQueue,^{
     if(s->_childStopped || s->_client)return;
     if(!ready || NSProcessInfo.processInfo.systemUptime>=s->_contextDeadline || s->_control!=[s _auxiliaryConnection] || ![s->_systemIdentity isEqual:[s _UUID]]){[s failChild:MGBSystemError(@"System context identity changed")];return;}
     // Actual typed roundtrip establishes a real peer before MGBClient checks it.
     s->_client=[[MGBClient alloc]initWithInitialItems:s.inputItems trustedAuxiliaryConnection:s->_control completion:^(MGBStatus status){
      MGBChildContext *c=weak;if(!c)return;
      dispatch_async(c->_childQueue,^{
       if(c->_childStopped)return;
       if(status!=MGBOK){[c failChild:MGBSystemError(@"Child handshake failed")];return;}
       [c->_client handoffOnQueue:dispatch_get_main_queue() installer:installer completion:^(MGBTransportLease *lease,MGBStatus result){
        MGBChildContext *v=weak;if(!v){[lease close];return;}
        dispatch_async(v->_childQueue,^{if(v->_childStopped){[lease close];return;}if(result!=MGBOK || !lease.ready){[v failChild:MGBSystemError(@"Child data handoff failed")];return;}v->_transport=lease;});
       } termination:^(MGBStatus reason){(void)reason;[weak failChild:MGBSystemError(@"Child data channel ended")];}];
      });
     }];
     if(!s->_client){[s failChild:MGBSystemError(@"Child auxiliary peer unavailable")];return;}
     [s->_client start];
    });
   }];
  } @catch(NSException *exception){(void)exception;[self failChild:MGBSystemError(@"Auxiliary interface configuration mismatch")];}
 });
}
- (void)mgbControlAlive:(NSUUID *)request reply:(void (^)(BOOL))reply {
 NSXPCConnection *caller=NSXPCConnection.currentConnection;
 BOOL valid=caller && caller==[self _auxiliaryConnection] && [[self _UUID] isEqual:request];reply(valid);
}
- (void)cancelRequestWithError:(NSError *)error {[self failChild:error];}
- (void)completeRequestReturningItems:(NSArray *)items completionHandler:(void (^)(BOOL))completion {
 [self ensureQueue];dispatch_async(_childQueue,^{if(self->_childStopped)return;self->_childStopped=YES;[self->_client cancel];[self->_transport close];self->_transport=nil;self->_control=nil;[super completeRequestReturningItems:items completionHandler:completion];});
}
- (void)dealloc {[_client cancel];[_transport close];}
@end
