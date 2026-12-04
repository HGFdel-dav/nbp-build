#import "MGBConnectionEvents.h"
@implementation MGBConnectionEvents {
 NSLock *_lock;dispatch_queue_t _notifications;MGBStatus _status;
 void (^_observer)(MGBStatus);__weak NSXPCConnection *_connection;
}
- (instancetype)initWithConnection:(NSXPCConnection *)connection {
 if(!(self=[super init]))return nil;
 _lock=[NSLock new];_notifications=dispatch_queue_create("com.openminis.gecko.connection.events",DISPATCH_QUEUE_SERIAL);_connection=connection;
 // This relay survives ownership handoff unchanged. A copied/in-flight old
 // handler always records termination BEFORE any callback queues are involved.
 MGBConnectionEvents *events=self;
 void (^lost)(void)=^{[events observe:MGBTransportError];};
 connection.interruptionHandler=lost;connection.invalidationHandler=lost;
 return self;
}
- (NSXPCConnection *)connection {return _connection;}
- (MGBStatus)status {[_lock lock];MGBStatus s=_status;[_lock unlock];return s;}
- (void)notifyCurrent {
 dispatch_async(_notifications,^{
  [self->_lock lock];void (^observer)(MGBStatus)=self->_observer;MGBStatus s=self->_status;[self->_lock unlock];
  if(observer && s!=MGBOK)observer(s);
 });
}
- (void)observe:(MGBStatus)reason {
 [_lock lock];BOOL first=_status==MGBOK;
 if(first)_status=reason==MGBOK?MGBTransportError:reason;
 [_lock unlock];if(first)[self notifyCurrent];
}
- (void)setObserver:(void (^)(MGBStatus))observer {
 [_lock lock];_observer=[observer copy];BOOL ended=_status!=MGBOK;[_lock unlock];
 // Even if an old observer was already claimed, the NEW owner sees the sticky
 // event and also rechecks status synchronously before all lease operations.
 if(ended && observer)[self notifyCurrent];
}
@end
