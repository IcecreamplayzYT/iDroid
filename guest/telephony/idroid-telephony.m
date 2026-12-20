// SPDX-License-Identifier: GPL-3.0-or-later

// Bridges Android carrier calls and Dual-SIM radio status (TelephonyLink /
// IdroidInCallService) into iOS. Connects to /dev/idroid-telephony
// (open_bridge -> telephony.sock) using length-prefixed UTF-8 JSON frames:
//  - Publishes Dual-SIM carrier name, signal strength bars (0..4), and 5G/LTE
//    network type into SpringBoard's status bar via SystemStatus
//    (STTelephonyStatusDomainPublisher).
//  - Bridges incoming/outgoing call state and actions via CallKit (CXProvider).
#import <CallKit/CallKit.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <dlfcn.h>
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

// Maps Android network_type strings to SystemStatus STTelephonyDataNetworkType values.
static NSUInteger st_data_network_type(NSString* label) {
  if (![label isKindOfClass:NSString.class] || label.length == 0) return 0;
  if ([label isEqualToString:@"5G+"]) return 11;
  if ([label isEqualToString:@"5G"]) return 10;
  if ([label isEqualToString:@"5GE"]) return 9;
  if ([label isEqualToString:@"LTE"]) return 6;
  if ([label isEqualToString:@"4G"]) return 5;
  if ([label isEqualToString:@"3G"]) return 4;
  if ([label isEqualToString:@"E"]) return 3;
  if ([label isEqualToString:@"G"]) return 2;
  if ([label isEqualToString:@"1x"]) return 1;
  return 0;
}

static void safe_set_kvc(id obj, NSString* key, id value) {
  if (!obj || !key) return;
  @try {
    [obj setValue:value forKey:key];
  } @catch (NSException* ignored) {
  }
}

@interface IdroidTelephonyBridge : NSObject <CXProviderDelegate>
@property(nonatomic, strong) CXProvider* provider;
@property(nonatomic, strong) id statusPublisher;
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

  dlopen("/System/Library/PrivateFrameworks/SystemStatus.framework/SystemStatus",
         RTLD_LAZY | RTLD_LOCAL);
  Class pubCls = objc_lookUpClass("STTelephonyStatusDomainPublisher");
  if (pubCls) {
    _statusPublisher = [[pubCls alloc] init];
  }
  return self;
}

- (void)sendCommand:(NSDictionary*)cmd {
  dispatch_async(self.writeQueue, ^{
    if (self.sockFd >= 0) send_json(self.sockFd, cmd);
  });
}

- (void)publishStatusBarSims:(NSArray*)sims {
  if (!self.statusPublisher) return;
  SEL updateSel = sel_registerName("updateDataWithBlock:");
  if (![self.statusPublisher respondsToSelector:updateSel]) return;

  NSArray* simsCopy = [sims isKindOfClass:NSArray.class] ? [sims copy] : @[];
  void (^block)(id) = ^(id mutableData) {
    if (!mutableData) return;
    Class simCls = objc_lookUpClass("STMutableTelephonyStatusDomainSIMInfo");
    if (!simCls) return;

    NSUInteger count = simsCopy.count;
    safe_set_kvc(mutableData, @"cellularRadioCapabilityEnabled", @(count > 0));
    safe_set_kvc(mutableData, @"dualSIMEnabled", @(count > 1));
    safe_set_kvc(mutableData, @"radioModuleDead", @NO);

    NSArray<NSString*>* slotKeys = @[@"SIMOneInfo", @"SIMTwoInfo"];
    for (NSUInteger i = 0; i < 2; ++i) {
      id simInfo = [[simCls alloc] init];
      if (i < count && [simsCopy[i] isKindOfClass:NSDictionary.class]) {
        NSDictionary* s = simsCopy[i];
        NSString* carrier = [s[@"carrier"] isKindOfClass:NSString.class] ? s[@"carrier"] : @"";
        if (carrier.length == 0 && [s[@"display_name"] isKindOfClass:NSString.class]) {
          carrier = s[@"display_name"];
        }
        NSInteger bars = [s[@"signal"] integerValue];
        if (bars < 0) bars = 0;
        if (bars > 4) bars = 4;
        NSUInteger netType = st_data_network_type(s[@"network_type"]);
        BOOL dataActive = [s[@"data_active"] boolValue];

        safe_set_kvc(simInfo, @"SIMPresent", @YES);
        safe_set_kvc(simInfo, @"serviceState", @2);          // Available
        safe_set_kvc(simInfo, @"cellularServiceState", @2);  // Available
        safe_set_kvc(simInfo, @"serviceDescription", carrier);
        safe_set_kvc(simInfo, @"secondaryServiceDescription", @"");
        safe_set_kvc(simInfo, @"signalStrengthBars", @(bars));
        safe_set_kvc(simInfo, @"maxSignalStrengthBars", @4);
        safe_set_kvc(simInfo, @"dataNetworkType", @(netType));
        safe_set_kvc(simInfo, @"providingDataConnection", @(dataActive));
        safe_set_kvc(simInfo, @"preferredForDataConnections", @(dataActive));
        safe_set_kvc(simInfo, @"registeredWithoutCellular", @NO);
        safe_set_kvc(simInfo, @"callForwardingEnabled", @NO);
      } else {
        safe_set_kvc(simInfo, @"SIMPresent", @NO);
        safe_set_kvc(simInfo, @"serviceState", @0);
        safe_set_kvc(simInfo, @"cellularServiceState", @0);
        safe_set_kvc(simInfo, @"signalStrengthBars", @0);
        safe_set_kvc(simInfo, @"maxSignalStrengthBars", @4);
      }
      safe_set_kvc(mutableData, slotKeys[i], simInfo);
    }
  };

  @try {
    ((void (*)(id, SEL, void (^)(id)))objc_msgSend)(self.statusPublisher, updateSel, block);
  } @catch (NSException* e) {
    [self sendCommand:@{@"op": @"log", @"msg": [NSString stringWithFormat:@"status bar publish failed: %@", e]}];
  }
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
    NSArray* sims = msg[@"sims"];
    NSArray* calls = msg[@"calls"];
    dispatch_async(dispatch_get_main_queue(), ^{
      [self publishStatusBarSims:sims];
      if ([calls isKindOfClass:NSArray.class]) {
        for (id item in calls) {
          if ([item isKindOfClass:NSDictionary.class]) {
            [self handleAndroidCall:item event:@"added"];
          }
        }
      }
    });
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
      [self sendCommand:@{
        @"op": @"log",
        @"msg": [NSString stringWithFormat:@"daemon connected (statusPublisher=%d)",
                 self.statusPublisher != nil ? 1 : 0]
      }];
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
