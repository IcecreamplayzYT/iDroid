// SPDX-License-Identifier: GPL-3.0-or-later

// Injected into MobilePhone.app (Phone.app) by ikernel (kernel/proc.cpp) when
// /usr/libexec/idroid-telephony.dylib is present. Because CommCenter and
// callservicesd are disabled in iDroid, Phone.app's dial button otherwise drops
// requests silently. This hook advertises telephony calling capability to
// TelephonyUtilities and forwards dial requests (and tel: URLs) to Android's
// TelephonyLink over /dev/idroid-telephony.
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static BOOL transfer_all(int fd, void* buf, size_t len, BOOL sending) {
  uint8_t* p = buf;
  while (len > 0) {
    ssize_t n = sending ? write(fd, p, len) : read(fd, p, len);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return NO;
    p += n;
    len -= (size_t)n;
  }
  return YES;
}

static BOOL send_dial_to_android(NSString* rawNumber) {
  if (![rawNumber isKindOfClass:NSString.class]) return NO;
  NSString* number = [rawNumber stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if ([number hasPrefix:@"tel:"]) number = [number substringFromIndex:4];
  else if ([number hasPrefix:@"telprompt:"]) number = [number substringFromIndex:10];
  NSString* decoded = [number stringByRemovingPercentEncoding];
  if (decoded.length > 0) number = decoded;
  if (number.length == 0) return NO;

  int fd = open("/dev/idroid-telephony", O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    NSLog(@"idroid-telephony-hook: cannot open /dev/idroid-telephony: %d", errno);
    return NO;
  }
  int yes = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
  struct timeval tv = {5, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

  NSData* body = [NSJSONSerialization dataWithJSONObject:@{@"op": @"dial", @"number": number}
                                                 options:0
                                                   error:nil];
  BOOL ok = NO;
  if (body && body.length > 0 && body.length <= 65536) {
    uint32_t len = htonl((uint32_t)body.length);
    ok = transfer_all(fd, &len, sizeof len, YES) &&
         transfer_all(fd, (void*)body.bytes, body.length, YES);
  }
  if (ok) {
    // Drain the initial state/reply briefly so Android reads the command before close.
    uint32_t rlen = 0;
    if (transfer_all(fd, &rlen, sizeof rlen, NO)) {
      rlen = ntohl(rlen);
      if (rlen > 0 && rlen <= (1u << 20)) {
        NSMutableData* tmp = [NSMutableData dataWithLength:rlen];
        transfer_all(fd, tmp.mutableBytes, rlen, NO);
      }
    }
  }
  close(fd);
  NSLog(@"idroid-telephony-hook: forwarded dial request (%s)", ok ? "ok" : "failed");
  return ok;
}

static NSString* extract_number_from_request(id req) {
  if (!req) return nil;
  if ([req isKindOfClass:NSString.class]) return req;
  if ([req isKindOfClass:NSURL.class]) {
    NSURL* u = req;
    return u.resourceSpecifier ?: u.absoluteString;
  }
  SEL handleSel = sel_registerName("handle");
  if ([req respondsToSelector:handleSel]) {
    id handle = ((id (*)(id, SEL))objc_msgSend)(req, handleSel);
    SEL valSel = sel_registerName("value");
    if (handle && [handle respondsToSelector:valSel]) {
      id val = ((id (*)(id, SEL))objc_msgSend)(handle, valSel);
      if ([val isKindOfClass:NSString.class] && [val length] > 0) return val;
    }
  }
  SEL destSel = sel_registerName("destinationID");
  if ([req respondsToSelector:destSel]) {
    id val = ((id (*)(id, SEL))objc_msgSend)(req, destSel);
    if ([val isKindOfClass:NSString.class] && [val length] > 0) return val;
  }
  SEL urlSel = sel_registerName("URL");
  if ([req respondsToSelector:urlSel]) {
    id val = ((id (*)(id, SEL))objc_msgSend)(req, urlSel);
    if ([val isKindOfClass:NSURL.class]) {
      NSURL* u = val;
      return u.resourceSpecifier ?: u.absoluteString;
    }
  }
  return nil;
}

static BOOL always_yes(id self, SEL cmd) {
  (void)self;
  (void)cmd;
  return YES;
}

static id hooked_dial_with_request(id self, SEL cmd, id request) {
  (void)self;
  (void)cmd;
  NSString* number = extract_number_from_request(request);
  if (number.length > 0) send_dial_to_android(number);
  return nil;
}

static void hooked_dial_with_request_completion(id self, SEL cmd, id request, void (^completion)(id)) {
  (void)self;
  (void)cmd;
  NSString* number = extract_number_from_request(request);
  if (number.length > 0) send_dial_to_android(number);
  if (completion) completion(nil);
}

static void hooked_launch_dial_request(id self, SEL cmd, id request, void (^completion)(NSError*)) {
  (void)self;
  (void)cmd;
  NSString* number = extract_number_from_request(request);
  if (number.length > 0) send_dial_to_android(number);
  if (completion) completion(nil);
}

static void (*orig_open_url)(id, SEL, NSURL*, NSDictionary*, void (^)(BOOL));
static void hooked_open_url(id self, SEL cmd, NSURL* url, NSDictionary* options, void (^completion)(BOOL)) {
  NSString* scheme = url.scheme.lowercaseString;
  if ([scheme isEqualToString:@"tel"] || [scheme isEqualToString:@"telprompt"]) {
    BOOL ok = send_dial_to_android(url.resourceSpecifier ?: url.absoluteString);
    if (completion) completion(ok);
    return;
  }
  if (orig_open_url) orig_open_url(self, cmd, url, options, completion);
}

static void override_class_bool(Class cls, const char* name) {
  if (!cls) return;
  Method m = class_getClassMethod(cls, sel_registerName(name));
  if (m) method_setImplementation(m, (IMP)always_yes);
}

static void override_instance(Class cls, const char* name, IMP imp) {
  if (!cls) return;
  Method m = class_getInstanceMethod(cls, sel_registerName(name));
  if (m) method_setImplementation(m, imp);
}

__attribute__((constructor)) static void install_telephony_hook(void) {
  const char* prog = getprogname();
  if (!prog || strcmp(prog, "MobilePhone") != 0) return;

  dlopen("/System/Library/PrivateFrameworks/TelephonyUtilities.framework/TelephonyUtilities",
         RTLD_LAZY | RTLD_LOCAL);

  Class caps = objc_lookUpClass("TUCallCapabilities");
  override_class_bool(caps, "supportsTelephonyCalls");
  override_class_bool(caps, "supportsPrimaryCalling");
  override_class_bool(caps, "isDirectTelephonyCallingCurrentlyAvailable");
  override_class_bool(caps, "canAttemptTelephonyCallsWithoutEmergency");

  Class center = objc_lookUpClass("TUCallCenter");
  override_instance(center, "dialWithRequest:", (IMP)hooked_dial_with_request);
  override_instance(center, "dialWithRequest:completion:", (IMP)hooked_dial_with_request_completion);
  override_instance(center, "launchAppForDialRequest:completion:", (IMP)hooked_launch_dial_request);

  Class app = objc_lookUpClass("UIApplication");
  if (app) {
    Method openUrl = class_getInstanceMethod(app, sel_registerName("openURL:options:completionHandler:"));
    if (openUrl) {
      orig_open_url = (void (*)(id, SEL, NSURL*, NSDictionary*, void (^)(BOOL)))method_getImplementation(openUrl);
      method_setImplementation(openUrl, (IMP)hooked_open_url);
    }
  }
}
