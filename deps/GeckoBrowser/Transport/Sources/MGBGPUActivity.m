#import "MGBGPUActivity.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
// Weak owners bound retained state; historical closed processes are not accumulated.
static NSMapTable *MGBGPUStates(void) {static NSMapTable *table;static dispatch_once_t once;dispatch_once(&once,^{table=[NSMapTable weakToStrongObjectsMapTable];});return table;}
static NSString *MGBGPUSummaryLocked(NSMapTable *table) {
 BOOL granted=NO,requesting=NO,background=NO;
 for(NSString *s in table.objectEnumerator){
  if([s hasSuffix:@"ordinary-role"] || [s hasPrefix:@"unavailable"])return @"limited-ordinary-role";
  granted|=[s isEqual:@"foreground-granted"];requesting|=[s isEqual:@"requesting"];background|=[s isEqual:@"background-released"];
 }
 return requesting?@"requesting":granted?@"foreground-granted":background?@"background-released":@"not-requested";
}
NSString *MGBGPUActivitySummary(void) {NSMapTable *t=MGBGPUStates();@synchronized(t){return MGBGPUSummaryLocked(t);}}
// Exact fixed WebKit/R interfaces; no guessed methods or entitlements.
@protocol MGBRBSAssertionObserving <NSObject>
- (void)assertionWillInvalidate:(id)assertion;
- (void)assertion:(id)assertion didInvalidateWithError:(NSError *)error;
@end
@interface NSObject (MGBRBSInterfaces)
+ (id)targetWithPid:(pid_t)pid;
+ (id)attributeWithDomain:(NSString *)domain name:(NSString *)name;
- (id)initWithExplanation:(NSString *)reason target:(id)target attributes:(NSArray *)attributes;
- (BOOL)acquireWithError:(NSError **)error;
- (void)invalidate;
- (void)addObserver:(id)observer;
- (void)removeObserver:(id)observer;
@end
NSNotificationName const MGBGPUActivityDidChangeNotification=@"Minis.Gecko.GPUActivity";
@class MGBRBSObserver;
@interface MGBGPUActivity ()
- (void)revoked:(id)assertion;
@end
@interface MGBRBSObserver : NSObject<MGBRBSAssertionObserving>
@property(nonatomic,weak) MGBGPUActivity *owner;
@end
@implementation MGBRBSObserver
- (void)assertionWillInvalidate:(id)assertion {[_owner revoked:assertion];}
- (void)assertion:(id)assertion didInvalidateWithError:(NSError *)error {(void)error;[_owner revoked:assertion];}
@end
@implementation MGBGPUActivity {
 NSLock *_closeLock;BOOL _closed;NSString *_state;
 NSXPCConnection *_connection;pid_t _pid;uid_t _uid;gid_t _gid;au_asid_t _asid;
 BOOL (^_stillCurrent)(NSXPCConnection *);BOOL (^_foreground)(void);
 void (^_changed)(NSString *);
 // Following fields are confined to main queue.
 BOOL _started,_wanted,_attempted;NSUInteger _generation;
 NSMutableArray *_notifications;id _assertion;MGBRBSObserver *_observer;
 dispatch_queue_t _worker;
}
- (instancetype)initWithConnection:(NSXPCConnection *)data stillCurrent:(BOOL (^)(NSXPCConnection *))current foreground:(BOOL (^)(void))foreground changed:(void (^)(NSString *))changed {
 if(!(self=[super init]))return nil;
 _closeLock=[NSLock new];_state=@"not-requested";_connection=data;
 _pid=data.processIdentifier;_uid=data.effectiveUserIdentifier;_gid=data.effectiveGroupIdentifier;_asid=data.auditSessionIdentifier;
 _stillCurrent=[current copy];_foreground=[foreground copy];_changed=[changed copy];
 _notifications=[NSMutableArray new];_worker=dispatch_queue_create("com.openminis.gecko.gpu-acquire",DISPATCH_QUEUE_SERIAL);
 return self;
}
- (BOOL)closed {[_closeLock lock];BOOL v=_closed;[_closeLock unlock];return v;}
- (NSString *)state {[_closeLock lock];NSString *v=_state;[_closeLock unlock];return v;}
- (void)publish:(NSString *)value {
 NSAssert(NSThread.isMainThread,@"main queue");
 [_closeLock lock];if(_closed && ![value isEqual:@"closed"]){[_closeLock unlock];return;}
 BOOL changed=![_state isEqual:value];_state=[value copy];[_closeLock unlock];
 if(changed){
  NSMapTable *table=MGBGPUStates();NSString *summary;
  @synchronized(table){if([value isEqual:@"closed"])[table removeObjectForKey:self];else [table setObject:value forKey:self];summary=MGBGPUSummaryLocked(table);}
  if(_changed)_changed(value);
  [NSNotificationCenter.defaultCenter postNotificationName:MGBGPUActivityDidChangeNotification object:self userInfo:@{@"state":summary}];
 }
}
- (BOOL)current {
 if(self.closed || _pid<=0 || !_connection || !_stillCurrent || !_foreground)return NO;
 if(_connection.processIdentifier!=_pid || _connection.effectiveUserIdentifier!=_uid || _connection.effectiveGroupIdentifier!=_gid || _connection.auditSessionIdentifier!=_asid)return NO;
 return _stillCurrent(_connection);
}
- (void)start {
 __weak MGBGPUActivity *weak=self;
 dispatch_async(dispatch_get_main_queue(),^{
  MGBGPUActivity *s=weak;if(!s || s.closed || s->_started)return;s->_started=YES;
  if(!s->_foreground){[s publish:@"unsupported-ordinary-role"];return;}
  for(NSNotificationName name in @[UISceneWillEnterForegroundNotification,UISceneDidActivateNotification,UISceneWillDeactivateNotification,UISceneDidEnterBackgroundNotification,UISceneDidDisconnectNotification]){
   id token=[NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note){(void)note;dispatch_async(dispatch_get_main_queue(),^{[weak reconcile];});}];
   [s->_notifications addObject:token];
  }
  [s reconcile];
 });
}
- (NSUInteger)advanceGeneration {[_closeLock lock];NSUInteger value=++_generation;[_closeLock unlock];return value;}
- (BOOL)currentGeneration:(NSUInteger)value {[_closeLock lock];BOOL valid=!_closed && value==_generation;[_closeLock unlock];return valid;}
- (void)releaseAssertion {
 [self advanceGeneration];id assertion=_assertion;MGBRBSObserver *observer=_observer;_assertion=nil;_observer=nil;observer.owner=nil;
 if(assertion){[assertion removeObserver:observer];[assertion invalidate];}
}
- (void)reconcile {
 NSAssert(NSThread.isMainThread,@"main queue");
 if(self.closed)return;
 if(![self current]){[self releaseAssertion];[self publish:@"unavailable-request-ended"];return;}
 BOOL wanted=_foreground();
 if(!wanted){_wanted=NO;_attempted=NO;[self releaseAssertion];[self publish:@"background-released"];return;}
 if(!_wanted){_wanted=YES;_attempted=NO;}
 if(_attempted)return;_attempted=YES;
 static dispatch_once_t frameworkOnce;
 dispatch_once(&frameworkOnce,^{if(!NSClassFromString(@"RBSAssertion"))(void)dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",RTLD_LAZY|RTLD_LOCAL);});
 Class targetClass=NSClassFromString(@"RBSTarget"),attributeClass=NSClassFromString(@"RBSDomainAttribute"),assertionClass=NSClassFromString(@"RBSAssertion");
 if(![targetClass respondsToSelector:@selector(targetWithPid:)] || ![attributeClass respondsToSelector:@selector(attributeWithDomain:name:)] || ![assertionClass instancesRespondToSelector:@selector(initWithExplanation:target:attributes:)] || ![assertionClass instancesRespondToSelector:@selector(acquireWithError:)] || ![assertionClass instancesRespondToSelector:@selector(addObserver:)] || ![assertionClass instancesRespondToSelector:@selector(removeObserver:)] || ![assertionClass instancesRespondToSelector:@selector(invalidate)]){[self publish:@"unsupported-ordinary-role"];return;}
 NSString *name=@"Workspace-ForegroundFocal";
 if(@available(iOS 26.0,*))name=@"SuspendableRole-UIFocal";
 id target=[targetClass targetWithPid:_pid];id attribute=[attributeClass attributeWithDomain:@"com.apple.frontboard" name:name];
 if(!target || !attribute){[self publish:@"unsupported-ordinary-role"];return;}
 id assertion=[[assertionClass alloc]initWithExplanation:@"Minis Gecko GPU foreground" target:target attributes:@[attribute]];
 if(!assertion){[self publish:@"unsupported-ordinary-role"];return;}
 MGBRBSObserver *observer=[MGBRBSObserver new];observer.owner=self;[assertion addObserver:observer];_assertion=assertion;_observer=observer;
 NSUInteger generation=[self advanceGeneration];[self publish:@"requesting"];
 __weak MGBGPUActivity *weak=self;
 dispatch_async(_worker,^{
  MGBGPUActivity *s=weak;
  if(!s || ![s currentGeneration:generation] || ![s current]){[assertion invalidate];return;}
  NSError *error=nil;BOOL acquired=[assertion acquireWithError:&error];
  // Do not publish NSError text: it may contain process paths or other data.
  dispatch_async(dispatch_get_main_queue(),^{
   MGBGPUActivity *v=weak;
   if(!v || v.closed || generation!=v->_generation || assertion!=v->_assertion || ![v current] || !v->_foreground()){
    [assertion invalidate];if(v && !v.closed && generation==v->_generation)[v reconcile];return;
   }
   if(!acquired || error){[v releaseAssertion];[v publish:@"denied-ordinary-role"];return;}
   [v publish:@"foreground-granted"];
  });
 });
}
- (void)revoked:(id)assertion {
 __weak MGBGPUActivity *weak=self;
 dispatch_async(dispatch_get_main_queue(),^{MGBGPUActivity *s=weak;if(!s || s.closed || s->_assertion!=assertion)return;[s releaseAssertion];[s publish:@"revoked-ordinary-role"];});
}
- (void)close {
 [_closeLock lock];if(_closed){[_closeLock unlock];return;}_closed=YES;[_closeLock unlock];
 // Retain self only until one cleanup turn; late acquisition can no longer grant.
 dispatch_async(dispatch_get_main_queue(),^{
  [self releaseAssertion];for(id token in self->_notifications)[NSNotificationCenter.defaultCenter removeObserver:token];[self->_notifications removeAllObjects];
  [self publish:@"closed"];
 });
}
- (void)dealloc {
 // All retained resources, not self, move to main cleanup. Never call an
 // overridable close method from dealloc or enqueue a block retaining self.
 id assertion=_assertion;MGBRBSObserver *observer=_observer;NSArray *tokens=[_notifications copy];observer.owner=nil;
 dispatch_async(dispatch_get_main_queue(),^{if(assertion){[assertion removeObserver:observer];[assertion invalidate];}for(id token in tokens)[NSNotificationCenter.defaultCenter removeObserver:token];});
}
@end
