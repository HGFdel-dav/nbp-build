/* Local XUL adapter replacing R's decoder-hook/endpoint-in-input launch path.
 * Real process owner and data transport live in GeckoView, exported via this
 * fixed embedding ABI. Missing symbols are an explicit launch failure.
 */
#include "NSExtensionUtils.h"
#include "LaunchError.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <memory>
#include <utility>
#import "mozilla/widget/GeckoViewSupport.h"
@protocol MGBEngineProcessHandle <NSObject>
- (xpc_connection_t)copyDataConnection;
- (void)invalidate;
@end
@protocol MGBContentIsolationPolicyProviding <NSObject>
- (NSInteger)mgbContentIsolationPolicyForVersion:(NSInteger)version;
@end
namespace mozilla::ipc {
void BEProcessCapabilityGrantDeleter::operator()(void * _Nullable grant) const {(void)grant;}
void NSExtensionProcess::StartProcess(bool foreground,const std::function<void(Result<NSExtensionProcess,LaunchError>&&)>& completion) {
 using Start=void (*)(BOOL,void (^)(id<MGBEngineProcessHandle>,NSError *));
 auto start=reinterpret_cast<Start>(dlsym(RTLD_DEFAULT,"MGBStartGeckoProcess"));
 if(!start){completion(Err(LaunchError("Minis Gecko process bridge missing")));return;}
 auto done=std::make_shared<std::function<void(Result<NSExtensionProcess,LaunchError>&&)>>(completion);
 start(foreground,^(id<MGBEngineProcessHandle> owner,NSError *error){
  if(error || !owner){(*done)(Err(LaunchError("Minis system context/data handoff failed")));return;}
  (*done)(NSExtensionProcess([owner retain]));
 });
}
DarwinObjectPtr<xpc_connection_t> NSExtensionProcess::MakeLibXPCConnection(){
 return AdoptDarwinObject([(id<MGBEngineProcessHandle>)mProcessObject copyDataConnection]);
}
void NSExtensionProcess::Invalidate(){[(id<MGBEngineProcessHandle>)mProcessObject invalidate];}
UniqueBEProcessCapabilityGrant NSExtensionProcess::GrantForegroundCapability(){return UniqueBEProcessCapabilityGrant(nullptr);}
NSExtensionProcess::NSExtensionProcess(const NSExtensionProcess& other):mProcessObject(other.mProcessObject){[(id)mProcessObject retain];}
NSExtensionProcess& NSExtensionProcess::operator=(const NSExtensionProcess& other){
 id previous=(id)mProcessObject;mProcessObject=other.mProcessObject;[(id)mProcessObject retain];[previous release];return *this;
}
NSExtensionProcess::~NSExtensionProcess(){[(id)mProcessObject release];}
NSExtensionContentIsolation ContentIsolationPolicyForCurrentProcess(){
 id process=mozilla::widget::GetCurrentProcessExtension();
 if(![process conformsToProtocol:@protocol(MGBContentIsolationPolicyProviding)])return NSExtensionContentIsolation::Unavailable;
 NSInteger policy=[(id<MGBContentIsolationPolicyProviding>)process mgbContentIsolationPolicyForVersion:1];
 // Named old-system policy is deliberately NOT converted into a successful
 // applyRestrictedSandbox result. Unknown values fail closed.
 if(policy==1)return NSExtensionContentIsolation::LegacyExtension;
 if(policy==2)return NSExtensionContentIsolation::RestrictedRevision1;
 return NSExtensionContentIsolation::Unavailable;
}
} // mozilla::ipc
