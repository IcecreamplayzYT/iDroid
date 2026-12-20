// SPDX-License-Identifier: GPL-3.0-or-later

// Bridges Android carrier calls (TelephonyLink / IdroidInCallService) into iOS via CallKit.
// Connects to /dev/idroid-telephony (open_bridge -> telephony.sock) using length-prefixed
// UTF-8 JSON frames. Incoming Android calls surface through CXProvider; user actions in
// CallKit (dial, answer, hang up, hold, mute, DTMF) are forwarded back to Android's
// TelecomManager / InCallService while the host modem handles cellular voice audio natively.
#import <CallKit/CallKit.h>
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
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

static BOOL send_json(int fd, NSDictionary* obj) {
  if (fd < 0 || !obj) return NO;
  NSError* err = nil;
  NSData* data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
  if (!data || data.length == 0 || data.length > 65536) return NO;
  uint32_t len = htonl((uint32_t)data.length);
  return transfer_all(fd, &len, sizeof len, YES) &&
         transfer_all(fd, (void*)data.bytes, data.length, YES);
}

static NSDictionary* read_json(int fd) {
  uint32_t len = 0;
  if (!transfer_all(fd, &len, sizeof len, NO)) return nil;
  len = ntohl(len);
  if (len == 0 || len > (1u << 20)) return nil;
  NSMutableData* data = [NSMutableData dataWithLength:len];
  if (!transfer_all(fd, data.mutableBytes, len, NO)) return nil;
  id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

@interface IdroidTelephonyBridge : NSObject <CXProviderDelegate>
@property(nonatomic, strong) CXProvider* provider;
@property(nonatomic, strong) NSMutableDictionary<NSString*, NSUUID*>* androidToUuid;
@property(nonatomic, strong) NSMutableDictionary<NSUUID*, NSString*>* uuidToAndroid;
@property(nonatomic, strong) dispatch_queue_t writeQueue;
@property(nonatomic, assign) int sockFd;
@end

@implementation IdroidTelephonyBridge

- (instancetype)init {
  self = [super init];
  if (!self) return nil;
  _androidToUuid = [NSMutableDictionary dictionary];
  _uuidToAndroid = [NSMutableDictionary dictionary];
  _writeQueue = dispatch_queue_create("dev.idroid.telephony.write", DISPATCH_QUEUE_SERIAL);
  _sockFd = -1;

  CXProviderConfiguration* cfg = [[CXProviderConfiguration alloc] init];
  cfg.supportsVideo = NO;
  cfg.maximumCallsPerCallGroup = 1;
  cfg.maximumCallGroups = 2;
  cfg.supportedHandleTypes = [NSSet setWithObject:@(CXHandleTypePhoneNumber)];
  _provider = [[CXProvider alloc] initWithConfiguration:cfg];
  [_provider setDelegate:self queue:dispatch_get_main_queue()];
  return self;
}

- (void)sendCommand:(NSDictionary*)cmd {
  dispatch_async(self.writeQueue, ^{
    if (self.sockFd >= 0) send_json(self.sockFd, cmd);
  });
}

- (void)handleAndroidCall:(NSDictionary*)call event:(NSString*)event {
  NSString* androidId = call[@"id"];
  if (![androidId isKindOfClass:NSString.class] || androidId.length == 0) return;
  NSString* number = [call[@"number"] isKindOfClass:NSString.class] ? call[@"number"] : @"";
  NSString* name = [call[@"name"] isKindOfClass:NSString.class] ? call[@"name"] : @"";
  NSString* state = [call[@"state"] isKindOfClass:NSString.class] ? call[@"state"] : @"";
  BOOL outgoing = [call[@"outgoing"] boolValue];

  NSUUID* uuid = self.androidToUuid[androidId];
  if ([event isEqualToString:@"removed"] || [state isEqualToString:@"disconnected"]) {
    if (uuid) {
      [self.provider reportCallWithUUID:uuid endedAtDate:[NSDate date] reason:CXCallEndedReasonRemoteEnded];
      [self.androidToUuid removeObjectForKey:androidId];
      [self.uuidToAndroid removeObjectForKey:uuid];
    }
    return;
  }

  if (!uuid) {
    uuid = [NSUUID UUID];
    self.androidToUuid[androidId] = uuid;
    self.uuidToAndroid[uuid] = androidId;
    if (!outgoing && [state isEqualToString:@"ringing"]) {
      CXCallUpdate* update = [[CXCallUpdate alloc] init];
      if (number.length > 0) {
        update.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:number];
      }
      update.localizedCallerName = name.length > 0 ? name : number;
      update.hasVideo = NO;
      update.supportsHolding = [call[@"can_hold"] boolValue];
      update.supportsDTMF = YES;
      [self.provider reportNewIncomingCallWithUUID:uuid update:update completion:^(NSError* error) {
        if (error) NSLog(@"idroid-telephony: incoming call report failed: %@", error);
      }];
    } else if (outgoing) {
      [self.provider reportOutgoingCallWithUUID:uuid startedConnectingAtDate:[NSDate date]];
    }
  }

  if (outgoing && [state isEqualToString:@"active"]) {
    [self.provider reportOutgoingCallWithUUID:uuid connectedAtDate:[NSDate date]];
  }
}

- (void)handleMessage:(NSDictionary*)msg {
  NSString* type = msg[@"type"];
  if (![type isKindOfClass:NSString.class]) return;
  if ([type isEqualToString:@"call"]) {
    NSDictionary* call = msg[@"call"];
    NSString* event = msg[@"event"];
    if ([call isKindOfClass:NSDictionary.class]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [self handleAndroidCall:call event:event];
      });
    }
  } else if ([type isEqualToString:@"state"]) {
    NSArray* calls = msg[@"calls"];
    if ([calls isKindOfClass:NSArray.class]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        for (id item in calls) {
          if ([item isKindOfClass:NSDictionary.class]) {
            [self handleAndroidCall:item event:@"added"];
          }
        }
      });
    }
  }
}

#pragma mark - CXProviderDelegate

- (void)providerDidReset:(CXProvider*)provider {
  [self.androidToUuid removeAllObjects];
  [self.uuidToAndroid removeAllObjects];
}

- (void)provider:(CXProvider*)provider performStartCallAction:(CXStartCallAction*)action {
  NSString* number = action.handle.value ?: @"";
  if (number.length == 0) {
    [action fail];
    return;
  }
  [self sendCommand:@{@"op": @"dial", @"number": number}];
  [action fulfill];
}

- (void)provider:(CXProvider*)provider performAnswerCallAction:(CXAnswerCallAction*)action {
  NSString* androidId = self.uuidToAndroid[action.callUUID] ?: @"";
  [self sendCommand:@{@"op": @"answer", @"id": androidId}];
  [action fulfill];
}

- (void)provider:(CXProvider*)provider performEndCallAction:(CXEndCallAction*)action {
  NSString* androidId = self.uuidToAndroid[action.callUUID] ?: @"";
  [self sendCommand:@{@"op": @"hangup", @"id": androidId}];
  if (androidId.length > 0) [self.androidToUuid removeObjectForKey:androidId];
  [self.uuidToAndroid removeObjectForKey:action.callUUID];
  [action fulfill];
}

- (void)provider:(CXProvider*)provider performSetHeldCallAction:(CXSetHeldCallAction*)action {
  NSString* androidId = self.uuidToAndroid[action.callUUID] ?: @"";
  [self sendCommand:@{@"op": @"hold", @"id": androidId, @"hold": @(action.onHold)}];
  [action fulfill];
}

- (void)provider:(CXProvider*)provider performSetMutedCallAction:(CXSetMutedCallAction*)action {
  [self sendCommand:@{@"op": @"mute", @"muted": @(action.muted)}];
  [action fulfill];
}

- (void)provider:(CXProvider*)provider performPlayDTMFCallAction:(CXPlayDTMFCallAction*)action {
  NSString* androidId = self.uuidToAndroid[action.callUUID] ?: @"";
  NSString* digits = action.digits ?: @"";
  if (digits.length > 0) {
    [self sendCommand:@{@"op": @"dtmf", @"id": androidId, @"digit": [digits substringToIndex:1]}];
  }
  [action fulfill];
}

- (void)runLoop {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    for (;;) {
      int fd = open("/dev/idroid-telephony", O_RDWR | O_CLOEXEC);
      if (fd < 0) {
        sleep(5);
        continue;
      }
      int yes = 1;
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
      dispatch_sync(self.writeQueue, ^{
        self.sockFd = fd;
      });
      for (;;) {
        NSDictionary* msg = read_json(fd);
        if (!msg) break;
        [self handleMessage:msg];
      }
      dispatch_sync(self.writeQueue, ^{
        self.sockFd = -1;
      });
      close(fd);
      sleep(2);
    }
  });
}

@end

int main(int argc, char* argv[]) {
  (void)argc;
  (void)argv;
  @autoreleasepool {
    IdroidTelephonyBridge* bridge = [[IdroidTelephonyBridge alloc] init];
    [bridge runLoop];
    [[NSRunLoop mainRunLoop] run];
  }
  return 0;
}
