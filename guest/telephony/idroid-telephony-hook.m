// SPDX-License-Identifier: GPL-3.0-or-later

// Injected into MobilePhone.app (Phone.app) by ikernel (kernel/proc.cpp) when
// /usr/libexec/idroid-telephony.dylib is present. Enables telephony calling
// capability in TelephonyUtilities and forwards dial requests (and tel: URLs)
// to Android's TelephonyLink over /dev/idroid-telephony, waiting for Android's
// reply frame before closing the socket.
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

static NSDictionary* read_json_frame(int fd) {
  uint32_t len = 0;
  if (!transfer_all(fd, &len, sizeof len, NO)) return nil;
  len = ntohl(len);
  if (len == 0 || len > (1u << 20)) return nil;
  NSMutableData* data = [NSMutableData dataWithLength:len];
  if (!transfer_all(fd, data.mutableBytes, len, NO)) return nil;
  id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

static BOOL send_json_and_wait_reply(NSDictionary* req, NSString* expectOp) {
  int fd = open("/dev/idroid-telephony", O_RDWR | O_CLOEXEC);
  if (fd < 0) return NO;
  int yes = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
  struct timeval tv = {5, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

  NSData* body = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
  if (!body || body.length == 0 || body.length > 65536) {
    close(fd);
    return NO;
  }
  uint32_t len = htonl((uint32_t)body.length);
  if (!transfer_all(fd, &len, sizeof len, YES) ||
      !transfer_all(fd, (void*)body.bytes, body.length, YES)) {
    close(fd);
    return NO;
  }

  // Android sends an initial "state" frame on connect, followed by our "reply" frame.
  BOOL ok = NO;
  for (int tries = 0; tries < 4; ++tries) {
    NSDictionary* msg = read_json_frame(fd);
    if (!msg) break;
    if ([msg[@"type"] isEqualToString:@"reply"] && [msg[@"op"] isEqualToString:expectOp]) {
      ok = [msg[@"ok"] boolValue];
      break;
    }
  }
  close(fd);
  return ok;
}

static void host_log(NSString* message) {
  if (message.length == 0) return;
  send_json_and_wait_reply(@{@"op": @"log", @"msg": message}, @"log");
}

static BOOL send_dial_to_android(NSString* rawNumber, const char* source) {
  if (![rawNumber isKindOfClass:NSString.class]) return NO;
  NSString* number = [rawNumber stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if ([number hasPrefix:@"tel:"]) number = [number substringFromIndex:4];
  else if ([number hasPrefix:@"telprompt:"]) number = [number substringFromIndex:10];
  NSRange q = [number rangeOfString:@"?"];
  if (q.location != NSNotFound) number = [number substringToIndex:q.location];
  NSString* decoded = [number stringByRemovingPercentEncoding];
  if (decoded.length > 0) number = decoded;
  if (number.length == 0) return NO;

  BOOL ok = send_json_and_wait_reply(@{@"op": @"dial", @"number": number}, @"dial");
  host_log([NSString stringWithFormat:@"hook(%s): dial len=%lu ok=%d",
            source, (unsigned long)number.length, ok ? 1 : 0]);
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

static id hooked_dial_1(id self, SEL cmd, id request) {
  (void)self;
  NSString* number = extract_number_from_request(request);
  if (number.length > 0) send_dial_to_android(number, sel_getName(cmd));
  else host_log([NSString stringWithFormat:@"hook(%s): no number in %@", sel_getName(cmd), NSStringFromClass([request class])]);
  return nil;
}

static void hooked_dial_2(id self, SEL cmd, id request, id secondArg) {
  (void)self;
  NSString* number = extract_number_from_request(request);
  if (number.length > 0) send_dial_to_android(number, sel_getName(cmd));
  else host_log([NSString stringWithFormat:@"hook(%s): no number in %@", sel_getName(cmd), NSStringFromClass([request class])]);
  if (secondArg && [secondArg isKindOfClass:NSClassFromString(@"NSBlock")]) {
    void (^completion)(id) = secondArg;
    completion(nil);
  }
}

static void (*orig_open_url_opts)(id, SEL, NSURL*, NSDictionary*, void (^)(BOOL));
static void hooked_open_url_opts(id self, SEL cmd, NSURL* url, NSDictionary* options, void (^completion)(BOOL)) {
  NSString* scheme = url.scheme.lowercaseString;
  if ([scheme isEqualToString:@"tel"] || [scheme isEqualToString:@"telprompt"]) {
    BOOL ok = send_dial_to_android(url.resourceSpecifier ?: url.absoluteString, "UIApplication.openURL:options:");
    if (completion) completion(ok);
    return;
  }
  if (orig_open_url_opts) orig_open_url_opts(self, cmd, url, options, completion);
}

static BOOL (*orig_ls_open)(id, SEL, NSURL*, NSDictionary*, NSError**);
static BOOL hooked_ls_open(id self, SEL cmd, NSURL* url, NSDictionary* options, NSError** err) {
  NSString* scheme = url.scheme.lowercaseString;
  if ([scheme isEqualToString:@"tel"] || [scheme isEqualToString:@"telprompt"]) {
    return send_dial_to_android(url.resourceSpecifier ?: url.absoluteString, sel_getName(cmd));
  }
  return orig_ls_open ? orig_ls_open(self, cmd, url, options, err) : NO;
}

static void override_class_bool(Class cls, const char* name) {
  if (!cls) return;
  Method m = class_getClassMethod(cls, sel_registerName(name));
  if (m) method_setImplementation(m, (IMP)always_yes);
}

static void hook_dial_methods_on_class(Class cls) {
  if (!cls) return;
  unsigned int count = 0;
  Method* methods = class_copyMethodList(cls, &count);
  for (unsigned int i = 0; i < count; ++i) {
    SEL sel = method_getName(methods[i]);
    const char* name = sel_getName(sel);
    if (!name) continue;
    if (!strstr(name, "dialWithRequest") && !strstr(name, "launchAppForDialRequest") &&
        strncmp(name, "dial:", 5) != 0) {
      continue;
    }
    unsigned int nargs = method_getNumberOfArguments(methods[i]);  // includes self, _cmd
    if (nargs == 3) {
      method_setImplementation(methods[i], (IMP)hooked_dial_1);
    } else if (nargs == 4) {
      method_setImplementation(methods[i], (IMP)hooked_dial_2);
    }
  }
  free(methods);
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
  hook_dial_methods_on_class(center);
  if (center) hook_dial_methods_on_class(class_getSuperclass(center));

  Class app = objc_lookUpClass("UIApplication");
  if (app) {
    Method openUrl = class_getInstanceMethod(app, sel_registerName("openURL:options:completionHandler:"));
    if (openUrl) {
      orig_open_url_opts = (void (*)(id, SEL, NSURL*, NSDictionary*, void (^)(BOOL)))method_getImplementation(openUrl);
      method_setImplementation(openUrl, (IMP)hooked_open_url_opts);
    }
  }

  Class ws = objc_lookUpClass("LSApplicationWorkspace");
  if (ws) {
    Method m = class_getInstanceMethod(ws, sel_registerName("openSensitiveURL:withOptions:error:"));
    if (m) {
      orig_ls_open = (BOOL (*)(id, SEL, NSURL*, NSDictionary*, NSError**))method_getImplementation(m);
      method_setImplementation(m, (IMP)hooked_ls_open);
    }
  }

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    host_log(@"MobilePhone hook installed");
  });
}
