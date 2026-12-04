#import "MGBIsolationPolicy.h"
#import <Security/Security.h>
#import <dlfcn.h>
// Signature reads reuse the SecTask ABI used by fixed R Shared/Utils.m.
// They audit our own signed declarations only; they do NOT measure the live
// sandbox and do NOT apply, disable or replace any sandbox profile.
typedef CFTypeRef (*MGBCreateTask)(CFAllocatorRef);
typedef CFTypeRef (*MGBCopyEntitlement)(CFTypeRef,CFStringRef,CFErrorRef *);
static NSInteger MGBReadSelectedPolicy(void) {
 NSBundle *b=NSBundle.mainBundle;
 NSString *identifier=@"com.openminis.app.GeckoHelper";
 NSDictionary *ext=b.infoDictionary[@"NSExtension"];
 if(![b.bundleIdentifier isEqual:identifier] ||
    ![b.infoDictionary[@"MGBContentIsolationPolicy"] isEqual:@"legacy-extension-v1"] ||
    ![ext[@"NSExtensionPointIdentifier"] isEqual:@"com.apple.ar.viewer"] ||
    ![ext[@"NSExtensionContextClass"] isEqual:@"MGBChildContext"])
   return MGBContentIsolationUnavailable;
 MGBCreateTask create=(MGBCreateTask)dlsym(RTLD_DEFAULT,"SecTaskCreateFromSelf");
 MGBCopyEntitlement copy=(MGBCopyEntitlement)dlsym(RTLD_DEFAULT,"SecTaskCopyValueForEntitlement");
 if(!create || !copy)return MGBContentIsolationUnavailable;
 CFTypeRef task=create(kCFAllocatorDefault);if(!task)return MGBContentIsolationUnavailable;
 BOOL valid=YES;
 // Exact local identities are positive evidence that reading the signature worked.
 for(NSString *key in @[@"application-identifier",@"com.apple.private.security.container-required"]){
  CFErrorRef error=NULL;CFTypeRef value=copy(task,(__bridge CFStringRef)key,&error);
  valid=valid && !error && value && CFGetTypeID(value)==CFStringGetTypeID() && [(__bridge NSString *)value isEqual:identifier];
  if(value)CFRelease(value);if(error)CFRelease(error);
 }
 for(NSString *key in @[@"com.apple.private.security.no-sandbox",@"platform-application",@"com.apple.security.application-groups",@"com.apple.private.security.storage.AppDataContainers",@"com.apple.private.security.storage.MobileDocuments"]){
  CFErrorRef error=NULL;CFTypeRef value=copy(task,(__bridge CFStringRef)key,&error);
  if(error)valid=NO;
  // Empty/false extra declarations are not in the reviewed exact helper signature.
  if(value){valid=NO;CFRelease(value);}if(error)CFRelease(error);
 }
 CFRelease(task);
 return valid?MGBContentIsolationLegacyExtension:MGBContentIsolationUnavailable;
}
NSInteger MGBSelectedContentIsolationPolicy(void) {
 static NSInteger policy=MGBContentIsolationUnavailable;static dispatch_once_t once;
 dispatch_once(&once,^{policy=MGBReadSelectedPolicy();});return policy;
}
NSString *MGBContentIsolationDescription(void) {
 return MGBSelectedContentIsolationPolicy()==MGBContentIsolationLegacyExtension
  ? @"legacy-extension-v1; signature declarations checked; restricted profile not applied; effective boundary not measured"
  : @"isolation policy unavailable or signed configuration differs";
}
