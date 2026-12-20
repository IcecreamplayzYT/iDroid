// SPDX-License-Identifier: GPL-3.0-or-later

// Syncs Android MediaStore photos and videos (PhotosLink) into iOS Photos via PHPhotoLibrary.
// Connects to /dev/idroid-photos (open_bridge -> photos.sock) using length-prefixed UTF-8 JSON
// and 64 KiB chunked binary streams. Tracks imported Android media IDs and modification times
// in /private/var/db/idroid-photos-imported.json so each item is imported at most once, and
// blocks on {"op":"watch"} between sync passes (0% idle CPU).
#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

static NSString* const kStatePath = @"/private/var/db/idroid-photos-imported.json";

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

static int open_photos_bridge(void) {
  int fd = open("/dev/idroid-photos", O_RDWR | O_CLOEXEC);
  if (fd < 0) return -1;
  int yes = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
  struct timeval tv = {60, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  return fd;
}

static NSDictionary* request_json(NSDictionary* req, int* keep_fd) {
  int fd = open_photos_bridge();
  if (fd < 0) return nil;
  NSData* body = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
  if (!body || body.length == 0 || body.length > 65536) {
    close(fd);
    return nil;
  }
  uint32_t len = htonl((uint32_t)body.length);
  if (!transfer_all(fd, &len, sizeof len, YES) ||
      !transfer_all(fd, (void*)body.bytes, body.length, YES) ||
      !transfer_all(fd, &len, sizeof len, NO)) {
    close(fd);
    return nil;
  }
  len = ntohl(len);
  if (len == 0 || len > (16u << 20)) {
    close(fd);
    return nil;
  }
  NSMutableData* resp = [NSMutableData dataWithLength:len];
  if (!transfer_all(fd, resp.mutableBytes, len, NO)) {
    close(fd);
    return nil;
  }
  id obj = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
  if (![obj isKindOfClass:NSDictionary.class]) {
    close(fd);
    return nil;
  }
  if (keep_fd) {
    *keep_fd = fd;
  } else {
    close(fd);
  }
  return obj;
}

static NSMutableDictionary<NSString*, NSNumber*>* load_state(void) {
  NSData* data = [NSData dataWithContentsOfFile:kStatePath];
  if (!data) return [NSMutableDictionary dictionary];
  id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![obj isKindOfClass:NSDictionary.class]) return [NSMutableDictionary dictionary];
  return [obj mutableCopy];
}

static void save_state(NSDictionary* state) {
  NSData* data = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
  if (!data) return;
  [data writeToFile:kStatePath atomically:YES];
}

static BOOL download_media(NSString* token, NSURL* destURL) {
  int fd = -1;
  NSDictionary* header = request_json(@{@"op": @"read", @"id": token}, &fd);
  if (!header || ![header[@"ok"] boolValue] || fd < 0) {
    if (fd >= 0) close(fd);
    return NO;
  }
  int out = open(destURL.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0600);
  if (out < 0) {
    close(fd);
    return NO;
  }
  NSMutableData* buf = [NSMutableData dataWithLength:65536];
  BOOL ok = YES;
  for (;;) {
    uint32_t chunk = 0;
    if (!transfer_all(fd, &chunk, sizeof chunk, NO)) {
      ok = NO;
      break;
    }
    chunk = ntohl(chunk);
    if (chunk == 0) break;
    if (chunk > buf.length || !transfer_all(fd, buf.mutableBytes, chunk, NO) ||
        !transfer_all(out, buf.mutableBytes, chunk, YES)) {
      ok = NO;
      break;
    }
  }
  close(out);
  close(fd);
  if (!ok) unlink(destURL.fileSystemRepresentation);
  return ok;
}

static BOOL import_item(NSDictionary* item) {
  NSString* token = item[@"id"];
  NSString* name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"";
  BOOL isVideo = [item[@"video"] boolValue];
  long long takenMs = [item[@"taken_ms"] longLongValue];
  long long modSec = [item[@"modified"] longLongValue];

  NSString* ext = name.pathExtension;
  if (ext.length == 0) ext = isVideo ? @"mp4" : @"jpg";
  NSString* tmpName = [NSString stringWithFormat:@"idroid-photo-%@.%@", NSUUID.UUID.UUIDString, ext];
  NSURL* tmpURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tmpName]];

  if (!download_media(token, tmpURL)) return NO;

  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block BOOL imported = NO;
  [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
    PHAssetCreationRequest* req = [PHAssetCreationRequest creationRequestForAsset];
    PHAssetResourceType type = isVideo ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto;
    PHAssetResourceCreationOptions* opts = [[PHAssetResourceCreationOptions alloc] init];
    opts.shouldMoveFile = YES;
    if (name.length > 0) opts.originalFilename = name;
    [req addResourceWithType:type fileURL:tmpURL options:opts];
    if (takenMs > 0) {
      req.creationDate = [NSDate dateWithTimeIntervalSince1970:(double)takenMs / 1000.0];
    } else if (modSec > 0) {
      req.creationDate = [NSDate dateWithTimeIntervalSince1970:(double)modSec];
    }
  } completionHandler:^(BOOL success, NSError* error) {
    imported = success;
    if (!success) NSLog(@"idroid-photos: failed to import %@: %@", token, error);
    dispatch_semaphore_signal(sem);
  }];
  dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
  unlink(tmpURL.fileSystemRepresentation);
  return imported;
}

int main(int argc, char* argv[]) {
  (void)argc;
  (void)argv;
  @autoreleasepool {
    NSMutableDictionary<NSString*, NSNumber*>* state = load_state();
    long long seenGen = 0;
    for (;;) {
      NSDictionary* list = request_json(@{@"op": @"list", @"limit": @200}, NULL);
      if (!list) {
        sleep(5);
        continue;
      }
      seenGen = [list[@"generation"] longLongValue];
      NSArray* items = list[@"items"];
      BOOL dirty = NO;
      if ([items isKindOfClass:NSArray.class]) {
        for (id obj in items) {
          if (![obj isKindOfClass:NSDictionary.class]) continue;
          NSString* token = obj[@"id"];
          NSNumber* mod = obj[@"modified"];
          if (![token isKindOfClass:NSString.class] || ![mod isKindOfClass:NSNumber.class]) continue;
          NSNumber* prev = state[token];
          if (prev && prev.longLongValue == mod.longLongValue) continue;
          if (import_item(obj)) {
            state[token] = mod;
            dirty = YES;
          }
        }
      }
      if (dirty) save_state(state);

      NSDictionary* watch = request_json(@{
        @"op": @"watch",
        @"generation": @(seenGen),
        @"timeout_ms": @30000
      }, NULL);
      if (!watch) sleep(5);
    }
  }
  return 0;
}
