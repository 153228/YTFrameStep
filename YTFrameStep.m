#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Vision/Vision.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

static Class ControlsClass, PlayerViewClass, PlayerControllerClass;
static char PanelControllerKey;
static char LauncherHostKey, VisibilityKey, PanelKey, BoundaryTraceKey, RenderSyncKey, BookmarkSamplesKey;
static char StepAuditKey;
static char ScopedBookmarkKey, ScopedHostKey, ScopedHostUsedKey, ScopedRendererKey, ScopedSyncKey, RewindProbeKey;
static NSMutableArray<NSString *> *RenderHooks;
static Class HostRenderViewClass, HostSampleClass;
static BOOL LayerEnqueueHook, RendererEnqueueHook;
static _Thread_local NSUInteger TimelineOperation, TimelineCall;
static _Thread_local uintptr_t TimelineOwner;
static _Thread_local uintptr_t ManualSeekController;
static _Thread_local BOOL PluginSeekInFlight, NativeSeekObservationInFlight;
static BOOL PlayerPlayHook, PlayerPauseHook, PlayerSeekHook;
static BOOL VideoPlayHook, VideoPauseHook, VideoSeekHook;
static NSString * const FlashStartLabel = @"flash start";
static NSString * const LateFlashLabel = @"flash late end";

static SEL RendererFlushSelector(void) {
    return NSSelectorFromString(@"flushWithRemovalOfDisplayedImage:completionHandler:");
}

static Method RendererFlushMethod(Class cls) {
    Method method = cls ? class_getInstanceMethod(cls, RendererFlushSelector()) : NULL;
    if (!method || method_getNumberOfArguments(method) != 4) return NULL;
    char result[8] = {}, flag[8] = {}, callback[8] = {};
    method_getReturnType(method, result, sizeof(result));
    method_getArgumentType(method, 2, flag, sizeof(flag));
    method_getArgumentType(method, 3, callback, sizeof(callback));
    return result[0] == 'v' && (flag[0] == 'B' || flag[0] == 'c') &&
        callback[0] == '@' && callback[1] == '?' ? method : NULL;
}

static UIView *MirrorControl(UIView *controls);

static Method TypedMethod(id object, SEL selector, unsigned count, char result, char argument) {
    Method method = object ? class_getInstanceMethod(object_getClass(object), selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != count) return NULL;
    char encoding[32] = {};
    method_getReturnType(method, encoding, sizeof(encoding));
    if (encoding[0] != result) return NULL;
    if (argument) {
        method_getArgumentType(method, count - 1, encoding, sizeof(encoding));
        if (encoding[0] != argument) return NULL;
    }
    return method;
}

static id ReadObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return TypedMethod(object, selector, 2, '@', 0) ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

#include "ClipVideoInfo.inc"

extern void YTRefreshClipShelves(void);
extern void YTConfirmShelfPlayback(NSString *videoID, UIViewController *controller);

static double ReadTime(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (TypedMethod(object, selector, 2, 'd', 0)) return ((double (*)(id, SEL))objc_msgSend)(object, selector);
    if (TypedMethod(object, selector, 2, 'f', 0)) return ((float (*)(id, SEL))objc_msgSend)(object, selector);
    return NAN;
}

static int ReadFlag(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (TypedMethod(object, selector, 2, 'B', 0)) return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
    if (TypedMethod(object, selector, 2, 'c', 0)) return ((signed char (*)(id, SEL))objc_msgSend)(object, selector) != 0;
    return -1;
}

static NSString *VideoID(id controller) {
    for (NSString *key in @[@"currentVideoID", @"contentVideoID"]) {
        id value = ReadObject(controller, key);
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    return nil;
}

BOOL YTFinishShelfJump(UIViewController *controller, NSString *videoID, double target) {
    if (![VideoID(controller) isEqualToString:videoID] || !isfinite(target)) return NO;
    double clock = ReadTime(controller,@"currentVideoMediaTime");
    if (!isfinite(clock) || fabs(clock-target) > 1.35) return NO;
    SEL pause = @selector(pause);
    if (!TypedMethod(controller,pause,2,'v',0)) return NO;
    ((void (*)(id,SEL))objc_msgSend)(controller,pause);
    SEL seek = NSSelectorFromString(@"seekToTime:");
    BOOL doubleSeek = TypedMethod(controller,seek,3,'v','d') != NULL;
    BOOL floatSeek = !doubleSeek && TypedMethod(controller,seek,3,'v','f') != NULL;
    if (fabs(clock-target) > 0.015) {
        if (doubleSeek) ((void (*)(id,SEL,double))objc_msgSend)(controller,seek,target);
        else if (floatSeek) ((void (*)(id,SEL,float))objc_msgSend)(controller,seek,(float)target);
    }
    __weak UIViewController *weak = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        UIViewController *current = weak;
        if ([VideoID(current) isEqualToString:videoID] && ReadFlag(current,@"isPlaying") == 1 &&
            TypedMethod(current,pause,2,'v',0)) ((void (*)(id,SEL))objc_msgSend)(current,pause);
    });
    return YES;
}
static char LiveClipVideoKey;
static BOOL LiveClipPayload(id payload, NSString *videoID) {
    if (!payload || !videoID.length) return NO;
    id response = ReadObject(payload,@"playerResponse") ?: payload;
    id playerData = ReadObject(response,@"playerData");
    id details = ReadObject(response,@"videoDetails") ?: ReadObject(playerData,@"videoDetails");
    NSString *identifier = ClipInfoID(details) ?: ClipInfoID(playerData) ?: ClipInfoID(response);
    if (identifier.length && ![identifier isEqualToString:videoID]) return NO;
    return ReadFlag(payload,@"isLivePlayback") == 1 || ReadFlag(response,@"isLivePlayback") == 1 ||
        ReadFlag(ReadObject(response,@"streamingData"),@"isLivePlayback") == 1 ||
        (identifier.length && ReadFlag(details,@"isLive") == 1);
}

static BOOL IsLive(id controller) {
    if (!controller) return NO;
    id video = ReadObject(controller,@"activeVideo");
    NSString *identifier = VideoID(controller);
    NSString *reported = ClipInfoID(ReadObject(video,@"videoData"));
    BOOL matching = !reported.length || [reported isEqualToString:identifier];
    if (matching && (ReadFlag(controller,@"isLivePlayback") == 1 ||
        ReadFlag(video,@"isLive") == 1 || ReadFlag(video,@"isPeggedToLive") == 1)) return YES;
    return identifier.length && ([objc_getAssociatedObject(controller,&LiveClipVideoKey) isEqual:identifier] ||
        LiveClipPayload(ReadObject(controller,@"contentPlayerResponse"),identifier) ||
        LiveClipPayload(ReadObject(controller,@"playerResponse"),identifier));
}
static UIView *PlayerView(UIView *controls) {
    for (UIView *view = controls; view; view = view.superview) {
        if ([view isKindOfClass:PlayerViewClass]) return view;
    }
    return nil;
}

static UIViewController *PlayerController(UIView *view) {
    id delegate = ReadObject(view, @"playerViewDelegate");
    if ([delegate isKindOfClass:PlayerControllerClass]) return delegate;
    for (UIResponder *responder = view; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:PlayerControllerClass]) return (UIViewController *)responder;
    }
    return nil;
}

#include "NativeTransportProbe.inc"

static double ReadFormatFPS(id format, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    double fps = ReadTime(format, name);
    if (isfinite(fps) && fps > 0) return fps;
    if (TypedMethod(format, selector, 2, 'i', 0)) return ((int (*)(id, SEL))objc_msgSend)(format, selector);
    if (TypedMethod(format, selector, 2, 'I', 0)) return ((unsigned (*)(id, SEL))objc_msgSend)(format, selector);
    if (TypedMethod(format, selector, 2, 'q', 0)) return ((long long (*)(id, SEL))objc_msgSend)(format, selector);
    if (TypedMethod(format, selector, 2, 'Q', 0)) return ((unsigned long long (*)(id, SEL))objc_msgSend)(format, selector);
    id value = ReadObject(format, name);
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : NAN;
}

static double SelectedVideoFPS(id controller, NSString **diagnosis) {
    id video = ReadObject(controller, @"activeVideo");
    id format = ReadObject(video, @"selectedVideoFormat");
    NSString *field = nil;
    double fps = NAN;
    for (NSString *name in @[@"FPS", @"fps", @"frameRate"]) {
        double candidate = ReadFormatFPS(format, name);
        if (isfinite(candidate) && candidate > 0) {
            fps = candidate;
            field = name;
            break;
        }
    }
    if (diagnosis) {
        id value = ReadObject(format, @"qualityLabel");
        NSString *label = [value isKindOfClass:NSString.class] ? value : @"-";
        *diagnosis = [NSString stringWithFormat:
            @"activeVideo=%@ selectedVideoFormat=%@: %@ field=%@ FPS=%.6f",
            video ? NSStringFromClass([video class]) : @"-",
            format ? NSStringFromClass([format class]) : @"-", label, field ?: @"-", fps];
    }
    return fps;
}

@interface YTWeakSynchronizer : NSObject
@property (atomic, weak) AVSampleBufferRenderSynchronizer *value;
@end
@implementation YTWeakSynchronizer
@end

static AVSampleBufferRenderSynchronizer *SynchronizerForReceiver(id receiver) {
    YTWeakSynchronizer *reference = receiver ? objc_getAssociatedObject(receiver, &RenderSyncKey) : nil;
    return reference.value;
}

static void RememberSynchronizer(id receiver, AVSampleBufferRenderSynchronizer *synchronizer) {
    if (!receiver || !synchronizer) return;
    YTWeakSynchronizer *reference = [YTWeakSynchronizer new];
    reference.value = synchronizer;
    objc_setAssociatedObject(receiver, &RenderSyncKey, reference, OBJC_ASSOCIATION_RETAIN);
}

static UIView *HostRenderView(UIView *player, CALayer *displayLayer) {
    for (CALayer *layer = displayLayer; layer && layer != player.layer; layer = layer.superlayer) {
        id delegate = layer.delegate;
        if (HostRenderViewClass && [delegate isKindOfClass:HostRenderViewClass] &&
            ReadObject(delegate, @"displayLayer") == displayLayer) return delegate;
        id host = ReadObject(delegate, @"SBDLSampleBufferRenderingView");
        if (HostRenderViewClass && [host isKindOfClass:HostRenderViewClass] &&
            ReadObject(host, @"displayLayer") == displayLayer) return host;
    }
    return nil;
}

static void FindReadbackLayers(CALayer *layer, NSMutableArray<CALayer *> *matches, NSUInteger depth) {
    if (!layer || depth > 20 || matches.count > 1) return;
    if ([layer isKindOfClass:AVSampleBufferDisplayLayer.class]) {
        [matches addObject:layer];
        return;
    }
    for (CALayer *child in layer.sublayers) FindReadbackLayers(child, matches, depth + 1);
}

typedef NS_ENUM(NSUInteger, YTSampleHoldState) {
    YTSampleHoldInactive,
    YTSampleHoldWaitingForTarget,
    YTSampleHoldCollecting,
};

@interface YTSampleHold : NSObject
@property (nonatomic, weak) id renderer;
@property (nonatomic, strong) NSMutableArray *buffers;
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic, copy) void (^submitOriginal)(id, CMSampleBufferRef);
@property (nonatomic) YTSampleHoldState state;
@property (nonatomic) NSInteger lastFrame;
@property (atomic) BOOL returnedBeforePlay;
@property (nonatomic) BOOL dynamic;
@property (nonatomic) double target, actualStart, lastPTS;
@property (nonatomic) NSUInteger heldCount, deadlineToken;
@property (nonatomic) size_t heldBytes;
@property (nonatomic) CFTimeInterval armUntil;
- (void)armForTime:(double)target;
- (void)arm;
- (BOOL)isReady;
- (void)finishReplaying:(BOOL)replay reason:(NSString *)reason;
- (void)submit:(CMSampleBufferRef)buffer renderer:(id)renderer original:(void (^)(id, CMSampleBufferRef))original;
- (NSString *)snapshot;
@end

static BOOL SampleFrame(CMSampleBufferRef buffer, CMItemIndex index, NSInteger *frame) {
    CMSampleTimingInfo timing;
    if (CMSampleBufferGetSampleTimingInfo(buffer, index, &timing) != noErr ||
        !CMTIME_IS_NUMERIC(timing.presentationTimeStamp)) return NO;
    CMTime pts = CMTimeConvertScale(timing.presentationTimeStamp, 30, kCMTimeRoundingMethod_Default);
    if (CMTimeCompare(pts, timing.presentationTimeStamp) != 0 || pts.value < 0 || pts.value >= 600) return NO;
    *frame = (NSInteger)pts.value;
    return YES;
}

static double PresentationSeconds(CMSampleBufferRef buffer, CMItemIndex index) {
    CMSampleTimingInfo timing;
    if (CMSampleBufferGetSampleTimingInfo(buffer, index, &timing) != noErr) return NAN;
    return CMTimeGetSeconds(timing.presentationTimeStamp);
}

static CFDictionaryRef SampleFlags(CFArrayRef array, CMItemIndex index) {
    return array && index < CFArrayGetCount(array) ? CFArrayGetValueAtIndex(array, index) : NULL;
}

static BOOL SplitMatches(CMSampleBufferRef original, CMSampleBufferRef part, CFRange range) {
    if (!part || CMSampleBufferGetNumSamples(part) != range.length) return NO;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(original);
    CMFormatDescriptionRef copiedFormat = CMSampleBufferGetFormatDescription(part);
    if (!format || !copiedFormat || !CFEqual(format, copiedFormat) ||
        (CMSampleBufferGetDataBuffer(original) && !CMSampleBufferGetDataBuffer(part))) return NO;
    CFArrayRef originalFlags = CMSampleBufferGetSampleAttachmentsArray(original, false);
    CFArrayRef partFlags = CMSampleBufferGetSampleAttachmentsArray(part, false);
    for (CMItemIndex i = 0; i < range.length; i++) {
        CMSampleTimingInfo source, copied;
        if (CMSampleBufferGetSampleTimingInfo(original, range.location + i, &source) != noErr ||
            CMSampleBufferGetSampleTimingInfo(part, i, &copied) != noErr ||
            CMTimeCompare(source.presentationTimeStamp, copied.presentationTimeStamp) ||
            CMTimeCompare(source.decodeTimeStamp, copied.decodeTimeStamp) ||
            CMTimeCompare(source.duration, copied.duration) ||
            CMSampleBufferGetSampleSize(original, range.location + i) != CMSampleBufferGetSampleSize(part, i)) return NO;
        CFDictionaryRef sourceFlags = SampleFlags(originalFlags, range.location + i);
        CFDictionaryRef copiedFlags = SampleFlags(partFlags, i);
        if (sourceFlags && copiedFlags) {
            if (!CFEqual(sourceFlags, copiedFlags)) return NO;
        } else if ((sourceFlags && CFDictionaryGetCount(sourceFlags)) || (copiedFlags && CFDictionaryGetCount(copiedFlags))) {
            return NO;
        }
    }
    return YES;
}

@implementation YTSampleHold
- (instancetype)init {
    if ((self = [super init])) {
        _buffers = [NSMutableArray array];
        _events = [NSMutableArray array];
    }
    return self;
}

- (void)note:(NSString *)message {
    [self.events addObject:[NSString stringWithFormat:@"%.6f hold %@", CACurrentMediaTime(), message]];
}

- (void)arm {
    [self armForTime:179.0 / 30.0];
}

- (void)armForTime:(double)target {
    @synchronized (self) {
        if (self.state != YTSampleHoldInactive || self.buffers.count || !isfinite(target)) return;
        self.state = YTSampleHoldWaitingForTarget;
        self.lastFrame = 179;
        self.target = target;
        self.actualStart = self.lastPTS = NAN;
        self.heldCount = self.heldBytes = 0;
        self.armUntil = CACurrentMediaTime() + 0.65;
        self.returnedBeforePlay = NO;
        [self note:[NSString stringWithFormat:@"armed requestedPTS=%.9f dynamic=%d", target, self.dynamic]];
        if (!self.dynamic) return;
        NSUInteger token = ++self.deadlineToken;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            YTSampleHold *hold = weakSelf;
            if (!hold) return;
            @synchronized (hold) {
                if (token == hold.deadlineToken) [hold finishReplaying:YES reason:@"manual hold expired"];
            }
        });
    }
}

- (BOOL)isReady {
    @synchronized (self) {
        return self.state == YTSampleHoldCollecting && self.lastFrame >= 188 && self.buffers.count > 0;
    }
}

- (void)finishReplaying:(BOOL)replay reason:(NSString *)reason {
    @synchronized (self) {
        YTSampleHoldState previous = self.state;
        self.state = YTSampleHoldInactive;
        id renderer = self.renderer;
        if (previous == YTSampleHoldInactive && !self.buffers.count) return;
        BOOL forward = replay && renderer && self.submitOriginal && self.buffers.count;
        self.deadlineToken++;
        [self note:[NSString stringWithFormat:@"%@ reason=%@ batches=%lu samples=%lu sourcePTS=%.9f endPTS=%.9f",
            forward ? @"replay" : @"discard", reason, (unsigned long)self.buffers.count,
            (unsigned long)self.heldCount, self.actualStart, self.lastPTS]];
        if (forward) {
            for (id entry in self.buffers) {
                CMSampleBufferRef buffer = (__bridge CMSampleBufferRef)entry;
                [self note:[NSString stringWithFormat:@"replay batch ptsFirst=%.9f count=%ld",
                    CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)), (long)CMSampleBufferGetNumSamples(buffer)]];
                self.submitOriginal(renderer, buffer);
            }
        }
        if (forward && [reason isEqualToString:@"player play before original"]) self.returnedBeforePlay = YES;
        [self.buffers removeAllObjects];
        self.submitOriginal = nil;
    }
}

- (void)submit:(CMSampleBufferRef)buffer renderer:(id)renderer original:(void (^)(id, CMSampleBufferRef))original {
    @synchronized (self) {
        if (self.state == YTSampleHoldInactive || renderer != self.renderer) {
            original(renderer, buffer);
            return;
        }
        CMItemCount count = CMSampleBufferGetNumSamples(buffer);
        CMItemIndex start = 0;
        if (self.state == YTSampleHoldWaitingForTarget) {
            if (self.dynamic && CACurrentMediaTime() > self.armUntil) {
                [self finishReplaying:YES reason:@"no matching visible sample during seek"];
                original(renderer, buffer);
                return;
            }
            CFArrayRef flags = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
            for (; start < count; start++) {
                NSInteger frame;
                CFDictionaryRef attachment = SampleFlags(flags, start);
                BOOL hidden = attachment && CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_DoNotDisplay) == kCFBooleanTrue;
                if (hidden) continue;
                if (self.dynamic) {
                    double pts = PresentationSeconds(buffer, start);
                    if (isfinite(pts) && pts >= self.target - 0.001 && pts <= self.target + 0.125) break;
                } else if (SampleFrame(buffer, start, &frame) && frame == 179) break;
            }
            if (start == count) {
                original(renderer, buffer);
                return;
            }
            self.actualStart = self.lastPTS = PresentationSeconds(buffer, start);
            start++;
            self.state = YTSampleHoldCollecting;
            self.submitOriginal = original;
            [self note:[NSString stringWithFormat:@"visible sample selected pts=%.9f", self.actualStart]];
        }
        if (start == count) {
            original(renderer, buffer);
            return;
        }

        NSInteger next = self.lastFrame + 1;
        double firstPTS = PresentationSeconds(buffer, start), lastPTS = self.lastPTS;
        size_t bytes = CMSampleBufferGetTotalSampleSize(buffer);
        BOOL ordered = (NSUInteger)(count - start) <= 120 - self.heldCount && bytes <= 16 * 1024 * 1024 - self.heldBytes;
        for (CMItemIndex i = start; ordered && i < count; i++, next++) {
            if (self.dynamic) {
                double pts = PresentationSeconds(buffer, i);
                ordered = isfinite(pts) && pts > lastPTS && pts - self.actualStart <= 2.0;
                lastPTS = pts;
            } else {
                NSInteger frame;
                ordered = SampleFrame(buffer, i, &frame) && frame == next;
            }
        }
        if (!ordered) {
            [self finishReplaying:YES reason:@"guard abort: sample order or hold limit"];
            original(renderer, buffer);
            return;
        }

        CMSampleBufferRef head = NULL, tail = NULL;
        if (start) {
            CFRange headRange = CFRangeMake(0, start), tailRange = CFRangeMake(start, count - start);
            BOOL split = CMSampleBufferCopySampleBufferForRange(kCFAllocatorDefault, buffer, headRange, &head) == noErr &&
                CMSampleBufferCopySampleBufferForRange(kCFAllocatorDefault, buffer, tailRange, &tail) == noErr &&
                SplitMatches(buffer, head, headRange) && SplitMatches(buffer, tail, tailRange);
            if (!split) {
                if (head) CFRelease(head);
                if (tail) CFRelease(tail);
                [self finishReplaying:YES reason:@"guard abort: verified split unavailable"];
                original(renderer, buffer);
                return;
            }
        }
        [self.buffers addObject:(__bridge id)(tail ?: buffer)];
        self.heldCount += (NSUInteger)(count - start);
        self.heldBytes += bytes;
        self.lastPTS = PresentationSeconds(buffer, count - 1);
        if (self.dynamic) {
            [self note:[NSString stringWithFormat:@"stored ptsFirst=%.9f ptsLast=%.9f count=%ld splitAt=%ld",
                firstPTS, self.lastPTS, (long)(count - start), (long)start]];
        } else {
            [self note:[NSString stringWithFormat:@"stored frames=%ld..%ld count=%ld splitAt=%ld",
                (long)self.lastFrame + 1, (long)next - 1, (long)(count - start), (long)start]];
            self.lastFrame = next - 1;
        }
        if (head) {
            original(renderer, head);
            CFRelease(head);
        }
        if (tail) CFRelease(tail);
    }
}

- (NSString *)snapshot {
    @synchronized (self) {
        return [self.events componentsJoinedByString:@"\n"];
    }
}
@end

static IOSurfaceID PictureSurface(CVImageBufferRef image) {
    if (!image || CFGetTypeID(image) != CVPixelBufferGetTypeID()) return 0;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(image);
    return surface ? IOSurfaceGetID(surface) : 0;
}

typedef struct {
    CMTime pts, duration;
    CFTimeInterval enqueued;
    IOSurfaceID surface;
    BOOL hidden;
} YTPictureSample;

enum { PictureSampleCapacity = 768 };

@interface YTPictureSamples : NSObject
@property (nonatomic, weak) id renderer;
- (void)observe:(CMSampleBufferRef)buffer;
- (void)clear;
- (NSString *)describeNear:(double)clock surface:(IOSurfaceID)surface;
- (NSString *)submissionsFrom:(double)origin to:(double)target;
- (CMTime)candidateAt:(CMTime)clock duration:(CMTime *)duration source:(NSString **)source;
- (void)noteClockRate:(float)rate target:(CMTime)target;
- (void)noteHostSeek;
- (void)reset;
@end

@implementation YTPictureSamples {
    YTPictureSample _history[PictureSampleCapacity];
    NSUInteger _written, _invalid;
    NSUInteger _flushGeneration;
    CFTimeInterval _flushAt, _clockJumpAt, _hostSeekAt, _resumedAt;
    CFTimeInterval _createdAt, _firstSampleAt;
    CMTime _clockJumpTarget;
}

- (instancetype)init {
    if ((self = [super init])) _createdAt = CACurrentMediaTime();
    return self;
}

- (void)clear {
    @synchronized (self) {
        _written = _invalid = _flushGeneration = 0;
        _flushAt = _clockJumpAt = _hostSeekAt = _resumedAt = _firstSampleAt = 0;
        _clockJumpTarget = kCMTimeInvalid;
    }
}

- (void)observe:(CMSampleBufferRef)buffer {
    CFArrayRef flags = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
    CMItemCount count = MIN(CMSampleBufferGetNumSamples(buffer), PictureSampleCapacity);
    IOSurfaceID surface = count == 1 ? PictureSurface(CMSampleBufferGetImageBuffer(buffer)) : 0;
    CFTimeInterval stamp = CACurrentMediaTime();
    @synchronized (self) {
        for (CMItemIndex index = 0; index < count; index++) {
            CMSampleTimingInfo timing;
            if (CMSampleBufferGetSampleTimingInfo(buffer, index, &timing) != noErr ||
                !CMTIME_IS_NUMERIC(timing.presentationTimeStamp)) {
                _invalid++;
                continue;
            }
            CFDictionaryRef attachment = SampleFlags(flags, index);
            BOOL hidden = attachment && CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_DoNotDisplay) == kCFBooleanTrue;
            if (!_firstSampleAt) _firstSampleAt = stamp;
            _history[_written++ % PictureSampleCapacity] = (YTPictureSample){
                timing.presentationTimeStamp, timing.duration, stamp, surface, hidden
            };
        }
    }
}

- (void)noteClockRate:(float)rate target:(CMTime)target {
    @synchronized (self) {
        if (rate != 0) {
            _resumedAt = CACurrentMediaTime();
        } else if (CMTIME_IS_NUMERIC(target)) {
            _clockJumpAt = CACurrentMediaTime();
            _clockJumpTarget = target;
        }
    }
}

- (void)noteHostSeek {
    @synchronized (self) {
        _hostSeekAt = CACurrentMediaTime();
    }
}

- (void)reset {
    @synchronized (self) {
        _written = _invalid = 0;
        _firstSampleAt = 0;
        _flushGeneration++;
        _flushAt = CACurrentMediaTime();
    }
}

- (CMTime)candidateAt:(CMTime)clock duration:(CMTime *)duration source:(NSString **)source {
    *source = @"unavailable-clock";
    if (!CMTIME_IS_NUMERIC(clock)) return kCMTimeInvalid;
    @synchronized (self) {
        NSUInteger count = MIN(_written, PictureSampleCapacity);
        CMTime intervalPTS = kCMTimeInvalid, firstAllowed = kCMTimeInvalid;
        CMTime intervalDuration = kCMTimeInvalid, firstDuration = kCMTimeInvalid;
        BOOL hiddenCoversClock = NO;
        for (NSUInteger i = 0; i < count; i++) {
            YTPictureSample sample = _history[(_written - 1 - i) % PictureSampleCapacity];
            BOOL hasDuration = CMTIME_IS_NUMERIC(sample.duration) && sample.duration.value > 0;
            BOOL containsClock = hasDuration && CMTimeCompare(sample.pts, clock) <= 0 &&
                CMTimeCompare(clock, CMTimeAdd(sample.pts, sample.duration)) < 0;
            if (sample.hidden) {
                hiddenCoversClock |= containsClock;
                continue;
            }
            if (containsClock && (!CMTIME_IS_NUMERIC(intervalPTS) || CMTimeCompare(sample.pts, intervalPTS) > 0)) {
                intervalPTS = sample.pts;
                intervalDuration = sample.duration;
            }
            if (!CMTIME_IS_NUMERIC(firstAllowed) || CMTimeCompare(sample.pts, firstAllowed) < 0) {
                firstAllowed = sample.pts;
                firstDuration = sample.duration;
            }
        }
        if (CMTIME_IS_NUMERIC(intervalPTS)) {
            *source = @"clock-interval";
            *duration = intervalDuration;
            return intervalPTS;
        }
        *source = @"no-clock-interval";
        if (!hiddenCoversClock || !CMTIME_IS_NUMERIC(firstAllowed)) return kCMTimeInvalid;
        BOOL clockJumpMatches = _clockJumpAt > _resumedAt && fabs(_clockJumpAt - _flushAt) <= 0.75 &&
            fabs(CMTimeGetSeconds(CMTimeSubtract(clock, _clockJumpTarget))) <= 0.001;
        BOOL hostSeekMatches = _hostSeekAt > _resumedAt && fabs(_hostSeekAt - _flushAt) <= 0.75;
        if (!_flushGeneration || _resumedAt >= _flushAt || (!clockJumpMatches && !hostSeekMatches) ||
            _written > PictureSampleCapacity) {
            *source = @"seek-not-confirmed";
            return kCMTimeInvalid;
        }
        if (CACurrentMediaTime() - _flushAt < 0.25) {
            *source = @"seek-settling";
            return kCMTimeInvalid;
        }
        double delta = CMTimeGetSeconds(CMTimeSubtract(firstAllowed, clock));
        if (delta < 0 || delta > 0.125) {
            *source = @"seek-first-sample-too-far";
            return kCMTimeInvalid;
        }
        *source = clockJumpMatches ? @"seek-first-visible-clock" : @"seek-first-visible-host";
        *duration = firstDuration;
        return firstAllowed;
    }
}

- (NSString *)submissionsFrom:(double)origin to:(double)target {
    if (!isfinite(origin) || !isfinite(target)) return @"progress unavailable";
    @synchronized (self) {
        NSUInteger count = MIN(_written, PictureSampleCapacity);
        double low = MAX(0, MIN(origin, target) - 0.20), high = MAX(origin, target) + 0.20;
        NSMutableArray<NSString *> *rows = [NSMutableArray array];
        NSUInteger matched = 0;
        double earliest = INFINITY, latest = -INFINITY;
        for (NSUInteger i = 0; i < count; i++) {
            YTPictureSample sample = _history[(_written - count + i) % PictureSampleCapacity];
            double pts = CMTimeGetSeconds(sample.pts);
            earliest = MIN(earliest, pts);
            latest = MAX(latest, pts);
            if (pts < low || pts > high) continue;
            matched++;
            [rows addObject:[NSString stringWithFormat:@"%.6f prehistory-submission ptsSeconds=%.9f hidden=%d",
                sample.enqueued, pts, sample.hidden]];
        }
        return [NSString stringWithFormat:@"prehistory retained=%lu matched=%lu overwritten=%lu flush=%.6f ptsCoverage=%.9f..%.9f filter=%.9f..%.9f\n%@",
            (unsigned long)count, (unsigned long)matched, (unsigned long)(_written - count), _flushAt,
            count ? earliest : NAN, count ? latest : NAN, low, high, [rows componentsJoinedByString:@"\n"]];
    }
}

- (NSString *)describeNear:(double)clock surface:(IOSurfaceID)surface {
    @synchronized (self) {
        NSUInteger count = MIN(_written, PictureSampleCapacity), matches = 0;
        NSMutableArray<NSString *> *nearby = [NSMutableArray array];
        NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
        NSMutableArray<NSString *> *sharedSurface = [NSMutableArray array];
        CFTimeInterval now = CACurrentMediaTime();
        YTPictureSample before = {0}, after = {0};
        double beforeTime = -INFINITY, afterTime = INFINITY, minimumPTS = INFINITY, maximumPTS = -INFINITY;
        NSUInteger covering = 0, coveringHidden = 0;
        for (NSUInteger i = 0; i < count; i++) {
            YTPictureSample sample = _history[(_written - 1 - i) % PictureSampleCapacity];
            double time = CMTimeGetSeconds(sample.pts);
            minimumPTS = MIN(minimumPTS, time);
            maximumPTS = MAX(maximumPTS, time);
            double duration = CMTimeGetSeconds(sample.duration);
            if (isfinite(duration) && duration > 0 && time <= clock && clock < time + duration) {
                covering++;
                if (sample.hidden) coveringHidden++;
            }
            if (surface && sample.surface == surface) {
                matches++;
                if (sharedSurface.count < 5) [sharedSurface addObject:[NSString stringWithFormat:@"%.9f@%.6f", time, sample.enqueued]];
            }
            if (!isfinite(clock) || fabs(time - clock) > 0.25) continue;
            if (!sample.hidden && time <= clock && time > beforeTime) {
                before = sample;
                beforeTime = time;
            }
            if (!sample.hidden && time >= clock && time < afterTime) {
                after = sample;
                afterTime = time;
            }
            if (nearby.count >= 40 || [seen containsObject:@(time)]) continue;
            [seen addObject:@(time)];
            [nearby addObject:[NSString stringWithFormat:@"pts=%lld/%d %.9f dur=%.9f allowDisplay=%d enqueued=%.6f ageMs=%.1f imageSurface=%u",
                (long long)sample.pts.value, sample.pts.timescale, time, CMTimeGetSeconds(sample.duration),
                !sample.hidden, sample.enqueued, (now - sample.enqueued) * 1000, (unsigned)sample.surface]];
        }
        return [NSString stringWithFormat:
            @"sample history count=%lu total=%lu invalid=%lu pictureSurface=%u surfaceMatches=%lu matchPTS=%@ clock=%.9f\n"
             "sample coverage created=%.6f firstSample=%.6f minPTS=%.9f maxPTS=%.9f covering=%lu coveringHidden=%lu\n"
             "seek evidence generation=%lu flush=%.6f clockJump=%.6f target=%.9f hostSeek=%.6f resumed=%.6f\n"
             "sample hypotheses visibleBefore=%.9f duration=%.9f visibleAfter=%.9f duration=%.9f\n%@",
            (unsigned long)count, (unsigned long)_written, (unsigned long)_invalid, (unsigned)surface,
            (unsigned long)matches, [sharedSurface componentsJoinedByString:@","], clock,
            _createdAt, _firstSampleAt, count ? minimumPTS : NAN, count ? maximumPTS : NAN,
            (unsigned long)covering, (unsigned long)coveringHidden, (unsigned long)_flushGeneration, _flushAt, _clockJumpAt, CMTimeGetSeconds(_clockJumpTarget), _hostSeekAt, _resumedAt,
            isfinite(beforeTime) ? beforeTime : NAN,
            isfinite(beforeTime) ? CMTimeGetSeconds(before.duration) : NAN, isfinite(afterTime) ? afterTime : NAN,
            isfinite(afterTime) ? CMTimeGetSeconds(after.duration) : NAN,
            nearby.count ? [nearby componentsJoinedByString:@"\n"] : @"no submitted samples near playback clock"];
    }
}
@end

@interface YTBookmarkScope : NSObject
@property (atomic, weak) id player, video, host, renderer, sync, source;
@property (nonatomic, strong, readonly) YTPictureSamples *history;
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, strong) id selectedFormat;
@property (nonatomic) BOOL awaitingSource;
@property (atomic, weak) YTPictureSamples *confirmedPanelHistory;
- (void)invalidate:(NSString *)reason;
- (void)recordEvent:(NSString *)reason;
- (void)flushed;
- (void)observe:(CMSampleBufferRef)buffer;
- (NSString *)diagnosis;
@end

@implementation YTBookmarkScope {
    NSMutableArray<NSString *> *_recentEvents;
    CMFormatDescriptionRef _format;
}

- (instancetype)init {
    if ((self = [super init])) {
        _history = [YTPictureSamples new];
        _recentEvents = [NSMutableArray array];
        [self invalidate:@"video-activation"];
    }
    return self;
}

- (void)dealloc {
    if (_format) CFRelease(_format);
}

- (void)recordEvent:(NSString *)reason {
    if (_recentEvents.count == 8) [_recentEvents removeObjectAtIndex:0];
    [_recentEvents addObject:[NSString stringWithFormat:@"%@@%.6f", reason, CACurrentMediaTime()]];
}

- (void)invalidate:(NSString *)reason {
    @synchronized (self) {
        [self.history clear];
        [objc_getAssociatedObject(self.renderer, &BookmarkSamplesKey) clear];
        if (_format) CFRelease(_format);
        _format = NULL;
        [self recordEvent:reason];
    }
}

- (void)flushed {
    @synchronized (self) {
        [self.history reset];
        [self recordEvent:@"renderer-flush"];
    }
}

- (void)observe:(CMSampleBufferRef)buffer {
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(buffer);
    if (format != _format && format && (!_format || !CFEqual(format, _format))) {
        if (_format) [self invalidate:@"sample-format-changed"];
        _format = (CMFormatDescriptionRef)CFRetain(format);
    }
    [self.history observe:buffer];
}

- (NSString *)diagnosis {
    @synchronized (self) {
        return [NSString stringWithFormat:@"video=%p host=%p renderer=%p sync=%p awaitingSource=%d events=%@",
            self.video, self.host, self.renderer, self.sync, self.awaitingSource,
            [_recentEvents componentsJoinedByString:@","]];
    }
}
@end

static BOOL ScopeIsCurrent(YTBookmarkScope *scope) {
    id player = scope.player;
    id video = scope.video;
    return player && video && objc_getAssociatedObject(player, &ScopedBookmarkKey) == scope &&
        objc_getAssociatedObject(video, &ScopedBookmarkKey) == scope;
}

static void DetachScopedRenderer(YTBookmarkScope *scope) {
    id renderer = scope.renderer, sync = scope.sync;
    if (renderer && objc_getAssociatedObject(renderer, &ScopedRendererKey) == scope) {
        objc_setAssociatedObject(renderer, &ScopedRendererKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
    if (sync && objc_getAssociatedObject(sync, &ScopedSyncKey) == scope) {
        objc_setAssociatedObject(sync, &ScopedSyncKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
    scope.renderer = scope.sync = scope.source = nil;
    scope.history.renderer = nil;
}

static void DetachScopedHost(YTBookmarkScope *scope) {
    id host = scope.host;
    if (host && objc_getAssociatedObject(host, &ScopedHostKey) == scope) {
        objc_setAssociatedObject(host, &ScopedHostKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
    scope.host = nil;
}

static void AttachScopedHost(YTBookmarkScope *scope, id renderingView) {
    if (!scope) return;
    id host = [renderingView isKindOfClass:HostRenderViewClass] ? renderingView :
        ReadObject(renderingView, @"SBDLSampleBufferRenderingView");
    if (![host isKindOfClass:HostRenderViewClass]) host = nil;
    @synchronized (scope) {
        if (!ScopeIsCurrent(scope) || scope.host == host) return;
        if (scope.host) [scope invalidate:@"rendering-view-changed"];
        DetachScopedRenderer(scope);
        DetachScopedHost(scope);
        scope.host = host;
        scope.confirmedPanelHistory = nil;
        scope.awaitingSource = objc_getAssociatedObject(host, &ScopedHostUsedKey) != nil;
        if (host) {
            objc_setAssociatedObject(host, &ScopedHostKey, scope, OBJC_ASSOCIATION_RETAIN);
            objc_setAssociatedObject(host, &ScopedHostUsedKey, @YES, OBJC_ASSOCIATION_RETAIN);
        }
    }
}

static void BindScopedRenderer(id host, id source, id sync, BOOL activation) {
    YTBookmarkScope *scope = objc_getAssociatedObject(host, &ScopedHostKey);
    if (!scope) return;
    @synchronized (scope) {
        if (!ScopeIsCurrent(scope) || scope.host != host || (scope.awaitingSource && !activation)) return;
        if (!activation && source && scope.source && scope.source != source) return;
        if (![sync isKindOfClass:AVSampleBufferRenderSynchronizer.class]) sync = nil;
        if (activation) {
            if (scope.source && scope.source != source) [scope invalidate:@"frame-source-changed"];
            if (source) [scope recordEvent:@"source-event"];
            scope.source = source;
            scope.awaitingSource = NO;
        }
        if (!scope.renderer || activation) {
            id layer = ReadObject(host, @"displayLayer");
            id renderer = ReadObject(layer, @"sampleBufferRenderer");
            if (scope.renderer && scope.renderer != renderer) {
                id previousSource = scope.source;
                [scope invalidate:@"renderer-changed"];
                DetachScopedRenderer(scope);
                scope.source = previousSource;
            }
            scope.renderer = renderer;
            scope.history.renderer = renderer;
            if (renderer) objc_setAssociatedObject(renderer, &ScopedRendererKey, scope, OBJC_ASSOCIATION_RETAIN);
            sync = sync ?: SynchronizerForReceiver(renderer) ?: SynchronizerForReceiver(layer);
        }
        if (sync && scope.sync != sync) {
            id previousSync = scope.sync;
            if (previousSync) {
                [scope invalidate:@"synchronizer-changed"];
                if (objc_getAssociatedObject(previousSync, &ScopedSyncKey) == scope) {
                    objc_setAssociatedObject(previousSync, &ScopedSyncKey, nil, OBJC_ASSOCIATION_RETAIN);
                }
            }
            scope.sync = sync;
            objc_setAssociatedObject(sync, &ScopedSyncKey, scope, OBJC_ASSOCIATION_RETAIN);
        }
    }
}

static void ObserveBookmarkSubmission(id renderer, CMSampleBufferRef buffer) {
    YTBookmarkScope *scope = objc_getAssociatedObject(renderer, &ScopedRendererKey);
    @synchronized (scope) {
        if (ScopeIsCurrent(scope) && scope.renderer == renderer) [scope observe:buffer];
        YTPictureSamples *samples = objc_getAssociatedObject(renderer, &BookmarkSamplesKey);
        if (samples.renderer == renderer) [samples observe:buffer];
    }
}

static NSData *RawPictureDigest(CVPixelBufferRef picture) {
    OSType format = CVPixelBufferGetPixelFormatType(picture);
    size_t width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture);
    size_t planeCount = CVPixelBufferGetPlaneCount(picture);
    size_t bytesPerComponent = 0;
    switch (format) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            bytesPerComponent = 1;
            break;
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            bytesPerComponent = 2;
            break;
        case kCVPixelFormatType_32BGRA:
            bytesPerComponent = 4;
            break;
        default:
            return nil;
    }
    BOOL packed = format == kCVPixelFormatType_32BGRA;
    if (planeCount != (packed ? 0 : 2) || !width || !height) return nil;
    if (CVPixelBufferLockBaseAddress(picture, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return nil;
    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    BOOL readable = YES;
    for (size_t plane = 0; plane < (packed ? 1 : planeCount); plane++) {
        size_t columns = packed ? width : CVPixelBufferGetWidthOfPlane(picture, plane);
        size_t rows = packed ? height : CVPixelBufferGetHeightOfPlane(picture, plane);
        size_t stride = packed ? CVPixelBufferGetBytesPerRow(picture) : CVPixelBufferGetBytesPerRowOfPlane(picture, plane);
        const uint8_t *bytes = packed ? CVPixelBufferGetBaseAddress(picture) : CVPixelBufferGetBaseAddressOfPlane(picture, plane);
        size_t activeBytes = columns * bytesPerComponent * (plane ? 2 : 1);
        if (!bytes || !rows || !activeBytes || activeBytes > stride || activeBytes > UINT32_MAX) {
            readable = NO;
            break;
        }
        for (size_t row = 0; row < rows; row++) CC_SHA256_Update(&sha, bytes + row * stride, (CC_LONG)activeBytes);
    }
    CVPixelBufferUnlockBaseAddress(picture, kCVPixelBufferLock_ReadOnly);
    if (!readable) return nil;
    uint64_t layout[] = {format, width, height};
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &sha);
    NSMutableData *result = [NSMutableData dataWithBytes:layout length:sizeof(layout)];
    [result appendBytes:digest length:sizeof(digest)];
    return result;
}

static CVPixelBufferRef CreateDigestBuffer(CVPixelBufferRef picture, OSType format, CVReturn *status) CF_RETURNS_RETAINED {
    CVPixelBufferRef result = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES};
    *status = CVPixelBufferCreate(kCFAllocatorDefault, CVPixelBufferGetWidth(picture),
        CVPixelBufferGetHeight(picture), format, (__bridge CFDictionaryRef)attributes, &result);
    return result;
}

static NSData *PictureDigest(CVPixelBufferRef picture, NSString **method) {
    OSType format = CVPixelBufferGetPixelFormatType(picture), uncompressed = 0;
    switch (format) {
        case kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange:
            uncompressed = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            break;
        case kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange:
            uncompressed = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
            break;
        case kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange:
            uncompressed = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
            break;
        case kCVPixelFormatType_Lossless_32BGRA:
            uncompressed = kCVPixelFormatType_32BGRA;
            break;
    }
    if (!uncompressed) {
        NSData *digest = RawPictureDigest(picture);
        *method = digest ? @"direct" : @"direct-unavailable";
        return digest;
    }

    CVReturn pixelStatus;
    CVPixelBufferRef normalized = CreateDigestBuffer(picture, uncompressed, &pixelStatus);
    OSStatus transferStatus = pixelStatus;
    NSData *digest = nil;
    if (normalized) {
        VTPixelTransferSessionRef transfer = NULL;
        transferStatus = VTPixelTransferSessionCreate(kCFAllocatorDefault, &transfer);
        if (transferStatus == noErr && transfer) {
            transferStatus = VTPixelTransferSessionTransferImage(transfer, picture, normalized);
            if (transferStatus == noErr) digest = RawPictureDigest(normalized);
        }
        if (transfer) CFRelease(transfer);
        CVPixelBufferRelease(normalized);
    }
    if (digest) {
        *method = [NSString stringWithFormat:@"pixel-transfer output=0x%08x", (unsigned)uncompressed];
        return digest;
    }

    CVPixelBufferRef rgb = CreateDigestBuffer(picture, kCVPixelFormatType_32BGRA, &pixelStatus);
    NSError *error = nil;
    if (rgb) {
        static CIContext *context;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}]; });
        CIImage *image = [CIImage imageWithCVPixelBuffer:picture];
        if (image && !CGRectIsEmpty(image.extent)) {
            CIRenderDestination *destination = [[CIRenderDestination alloc] initWithPixelBuffer:rgb];
            CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            destination.colorSpace = colorSpace;
            if (colorSpace) CGColorSpaceRelease(colorSpace);
            CIRenderTask *task = [context startTaskToRender:image toDestination:destination error:&error];
            if ([task waitUntilCompletedAndReturnError:&error] && !error) digest = RawPictureDigest(rgb);
        }
        CVPixelBufferRelease(rgb);
    }
    *method = digest ? [NSString stringWithFormat:@"core-image vtStatus=%d output=BGRA", (int)transferStatus] :
        [NSString stringWithFormat:@"conversion-unavailable vtStatus=%d pixelStatus=%d ciDomain=%@ ciCode=%ld",
            (int)transferStatus, (int)pixelStatus, error.domain ?: @"-", (long)error.code];
    return digest;
}

static BOOL ComparablePictureDigests(NSData *first, NSData *second) {
    const NSUInteger headerSize = 3 * sizeof(uint64_t);
    const NSUInteger signatureSize = headerSize + CC_SHA256_DIGEST_LENGTH;
    return first.length == signatureSize && second.length == signatureSize &&
        memcmp(first.bytes, second.bytes, headerSize) == 0;
}

static NSString *PictureAttachmentSummary(CVPixelBufferRef picture) {
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    for (CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate; mode <= kCVAttachmentMode_ShouldPropagate; mode++) {
        CFDictionaryRef copy = CVBufferCopyAttachments(picture, mode);
        NSDictionary *values = CFBridgingRelease(copy);
        NSMutableArray<NSString *> *keys = [NSMutableArray array];
        NSMutableArray<NSString *> *timing = [NSMutableArray array];
        for (id key in values) {
            if (![key isKindOfClass:NSString.class]) continue;
            [keys addObject:key];
            NSString *lower = [key lowercaseString];
            if (![lower containsString:@"time"] && ![lower containsString:@"pts"] && ![lower containsString:@"duration"]) continue;
            id value = values[key];
            if ([value isKindOfClass:NSDictionary.class]) {
                CMTime time = CMTimeMakeFromDictionary((__bridge CFDictionaryRef)value);
                if (CMTIME_IS_NUMERIC(time)) [timing addObject:[NSString stringWithFormat:@"%@=%lld/%d (%.9f)",
                    key, (long long)time.value, time.timescale, CMTimeGetSeconds(time)]];
                else [timing addObject:[NSString stringWithFormat:@"%@=unparsed dictionary", key]];
            } else if ([value isKindOfClass:NSNumber.class]) {
                [timing addObject:[NSString stringWithFormat:@"%@=%@ (raw scalar)", key, value]];
            } else if ([value isKindOfClass:NSValue.class] && strcmp([value objCType], @encode(CMTime)) == 0) {
                CMTime time = kCMTimeInvalid;
                [value getValue:&time size:sizeof(time)];
                [timing addObject:[NSString stringWithFormat:@"%@=%lld/%d (%.9f)",
                    key, (long long)time.value, time.timescale, CMTimeGetSeconds(time)]];
            }
        }
        [keys sortUsingSelector:@selector(compare:)];
        [groups addObject:[NSString stringWithFormat:@"mode=%u keys=[%@] timeValues=[%@]", mode,
            [keys componentsJoinedByString:@", "], [timing componentsJoinedByString:@", "]]];
    }
    return [groups componentsJoinedByString:@" "];
}

@interface YTBoundaryTrace : NSObject
@property (nonatomic, copy) NSString *phase;
@property (nonatomic, strong) NSMutableArray<NSString *> *rows;
@property (nonatomic) CFTimeInterval until;
@property (nonatomic) NSUInteger phaseRows;
@property (nonatomic) BOOL flashMarking;
@property (nonatomic) BOOL lateFlash;
@property (atomic, strong) YTSampleHold *sampleHold;
@property (atomic, strong) YTPictureSamples *pictureSamples;
@property (atomic) BOOL manualComparison, flushFirst;
@property (atomic) BOOL timeline;
@property (nonatomic) NSUInteger nextCall, nextOperation;
@property (atomic, copy) void (^observePicture)(NSUInteger);
- (NSUInteger)openOperation:(NSString *)description;
- (NSUInteger)enterCall:(NSString *)description;
- (void)recordEvent:(NSString *)event;
@property (nonatomic) CFTimeInterval flashUntil;
@property (nonatomic) BOOL flashReachedStart;
@property (nonatomic) BOOL flashCopyFailureLogged;
- (void)begin:(NSString *)phase label:(NSString *)label;
- (void)stop;
- (CMSampleBufferRef)copyFlashBuffer:(CMSampleBufferRef)buffer route:(NSString *)route CF_RETURNS_RETAINED;
- (void)record:(CMSampleBufferRef)buffer route:(NSString *)route;
- (NSString *)snapshot;
@end

@implementation YTBoundaryTrace
- (instancetype)init {
    if ((self = [super init])) _rows = [NSMutableArray array];
    return self;
}

- (void)begin:(NSString *)phase label:(NSString *)label {
    @synchronized (self) {
        self.phase = phase;
        self.until = CACurrentMediaTime() + (self.flushFirst ? 0.95 : 0.42);
        self.phaseRows = 0;
        BOOL early = self.flashMarking && [label isEqualToString:FlashStartLabel];
        BOOL late = self.lateFlash && [label isEqualToString:LateFlashLabel];
        self.flashUntil = early ? self.until + 0.33 : late ? self.until : 0;
        self.flashReachedStart = late;
        self.flashCopyFailureLogged = NO;
    }
}

- (NSUInteger)openOperation:(NSString *)description {
    @synchronized (self) {
        if (!self.timeline || !self.until || self.nextOperation >= 80) return 0;
        NSUInteger operation = ++self.nextOperation;
        self.phase = [NSString stringWithFormat:@"op=%lu", (unsigned long)operation];
        self.until = CACurrentMediaTime() + 0.45;
        self.phaseRows = 0;
        [self.rows addObject:[NSString stringWithFormat:@"%.6f %@ start %@", CACurrentMediaTime(), self.phase, description]];
        return operation;
    }
}

- (NSUInteger)enterCall:(NSString *)description {
    @synchronized (self) {
        if (!self.until || !self.timeline || !TimelineOperation) return 0;
        NSUInteger call = ++self.nextCall;
        [self recordEvent:[NSString stringWithFormat:@"call=%lu parent=%lu enter %@", (unsigned long)call,
            (unsigned long)TimelineCall, description]];
        return call;
    }
}

- (void)recordEvent:(NSString *)event {
    @synchronized (self) {
        CFTimeInterval stamp = CACurrentMediaTime();
        if (stamp <= self.until) {
            BOOL synchronous = self.timeline && TimelineOwner == (uintptr_t)(__bridge void *)self && TimelineOperation;
            [self.rows addObject:[NSString stringWithFormat:@"%.6f %@ %@", stamp,
                synchronous ? [NSString stringWithFormat:@"op=%lu syncCall=%lu", (unsigned long)TimelineOperation,
                    (unsigned long)TimelineCall] : self.timeline ? [self.phase stringByAppendingString:@" window"] : self.phase, event]];

        }
    }
}

- (void)stop {
    @synchronized (self) {
        self.until = 0;
        self.flashUntil = 0;
    }
}

- (CMSampleBufferRef)copyFlashBuffer:(CMSampleBufferRef)buffer route:(NSString *)route {
    @synchronized (self) {
        CFTimeInterval stamp = CACurrentMediaTime();
        if (![route isEqualToString:@"renderer"] || stamp > self.flashUntil) return NULL;
        CMTime start = CMTimeMake(179, 30);
        CMTime last = CMTimeMake(209, 30);
        CFArrayRef flags = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
        CMItemCount count = CMSampleBufferGetNumSamples(buffer);
        CMSampleBufferRef copy = NULL;
        CFArrayRef copiedFlags = NULL;
        NSUInteger changed = 0;
        for (CMItemIndex i = 0; i < count; i++) {
            CMSampleTimingInfo timing;
            if (CMSampleBufferGetSampleTimingInfo(buffer, i, &timing) != noErr ||
                !CMTIME_IS_NUMERIC(timing.presentationTimeStamp)) continue;
            CMTime pts = timing.presentationTimeStamp;
            int order = CMTimeCompare(pts, start);
            CFDictionaryRef originalFlags = flags && i < CFArrayGetCount(flags) ? CFArrayGetValueAtIndex(flags, i) : NULL;
            if (originalFlags && CFDictionaryGetValue(originalFlags, kCMSampleAttachmentKey_DoNotDisplay) == kCFBooleanTrue) continue;
            if (order == 0 && !self.flashReachedStart) {
                self.flashReachedStart = YES;
                [self.rows addObject:[NSString stringWithFormat:@"%.6f %@ flash start sample reached pts=%.9f", stamp, self.phase, CMTimeGetSeconds(pts)]];
            }
            if (!self.flashReachedStart || order <= 0 || CMTimeCompare(pts, last) > 0) continue;
            if (!copy) {
                OSStatus status = CMSampleBufferCreateCopy(kCFAllocatorDefault, buffer, &copy);
                if (status == noErr && copy) copiedFlags = CMSampleBufferGetSampleAttachmentsArray(copy, true);
            }
            CFMutableDictionaryRef attachment = copiedFlags && i < CFArrayGetCount(copiedFlags)
                ? (CFMutableDictionaryRef)CFArrayGetValueAtIndex(copiedFlags, i) : NULL;
            if (!attachment || attachment == originalFlags) {
                if (!self.flashCopyFailureLogged) {
                    [self.rows addObject:[NSString stringWithFormat:@"%.6f %@ flash mark skipped: independent attachments unavailable", stamp, self.phase]];
                    self.flashCopyFailureLogged = YES;
                }
                if (copy) CFRelease(copy);
                return NULL;
            }
            CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DoNotDisplay, kCFBooleanTrue);
            changed++;
            [self.rows addObject:[NSString stringWithFormat:@"%.6f %@ flash mark candidate ptsSeconds=%.9f", stamp, self.phase, CMTimeGetSeconds(pts)]];
        }
        if (changed) {
            [self.rows addObject:[NSString stringWithFormat:@"%.6f %@ flash copy submitted changed=%lu", stamp, self.phase, (unsigned long)changed]];
        }
        return copy;
    }
}

- (void)record:(CMSampleBufferRef)buffer route:(NSString *)route {
    CFTimeInterval stamp = CACurrentMediaTime();
    @synchronized (self) {
        NSUInteger limit = self.manualComparison ? 600 : 129;
        if (stamp > self.until || self.phaseRows > limit) return;
        CFArrayRef flags = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
        CMItemCount count = CMSampleBufferGetNumSamples(buffer);
        BOOL synchronous = self.timeline && TimelineOwner == (uintptr_t)(__bridge void *)self && TimelineOperation;
        NSString *context = synchronous ? [NSString stringWithFormat:@"op=%lu syncCall=%lu", (unsigned long)TimelineOperation,
            (unsigned long)TimelineCall] : self.timeline ? [self.phase stringByAppendingString:@" window"] : self.phase;
        NSUInteger previous = self.phaseRows;
        for (CMItemIndex i = 0; i < count && self.phaseRows < limit; i++) {
            CMSampleTimingInfo timing;
            if (CMSampleBufferGetSampleTimingInfo(buffer, i, &timing) != noErr) continue;
            CFDictionaryRef attachment = flags && i < CFArrayGetCount(flags) ? CFArrayGetValueAtIndex(flags, i) : NULL;
            BOOL hidden = attachment && CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_DoNotDisplay) == kCFBooleanTrue;
            BOOL immediate = attachment && CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately) == kCFBooleanTrue;
            BOOL sync = !attachment || CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_NotSync) != kCFBooleanTrue;
            CMTime pts = timing.presentationTimeStamp;
            [self.rows addObject:[NSString stringWithFormat:
                @"%.6f enqueue %@ route=%@ item=%ld/%ld pts=%lld/%d ptsSeconds=%.9f dts=%.9f doNotDisplay=%d immediate=%d sync=%d",
                stamp, context, route, (long)i + 1, (long)count, (long long)pts.value, pts.timescale,
                CMTimeGetSeconds(pts), CMTimeGetSeconds(timing.decodeTimeStamp), hidden, immediate, sync]];
            self.phaseRows++;
        }
        if (self.phaseRows == limit || self.phaseRows == previous) {
            [self.rows addObject:[NSString stringWithFormat:@"%.6f enqueue %@ route=%@ %@ count=%ld",
                stamp, self.phase, route, self.phaseRows == limit ? @"sample log limit" : @"timing unavailable", (long)count]];
            self.phaseRows++;
        }
    }
}

- (NSString *)snapshot {
    @synchronized (self) {
        return [self.rows componentsJoinedByString:@"\n"];
    }
}
@end

@interface YTRewindTrace : YTBoundaryTrace
- (instancetype)initWithTargetPTS:(double)pts nativeSeek:(BOOL)native;
- (void)seekSentAt:(CFTimeInterval)time;
- (void)rendererFlush:(id)renderer removeImage:(BOOL)removeImage hasCallback:(BOOL)hasCallback;
@property (nonatomic) BOOL tracePresentation;
- (CFTimeInterval)observeSubmission:(CMSampleBufferRef)buffer;
- (void)rendererEnqueueReturnedForSubmission:(CFTimeInterval)submittedAt enteredAt:(CFTimeInterval)enteredAt;
- (NSString *)targetSummary;
@end

@implementation YTRewindTrace {
    double _targetPTS;
    CFTimeInterval _sentAt;
    NSUInteger _flushes;
    BOOL _foundHidden, _foundVisible, _nativeSeek;
}

- (instancetype)initWithTargetPTS:(double)pts nativeSeek:(BOOL)native {
    if ((self = [super init])) {
        _targetPTS = pts;
        _nativeSeek = native;
    }
    return self;
}

- (void)seekSentAt:(CFTimeInterval)time {
    @synchronized (self) {
        _sentAt = time;
    }
}

- (void)rendererFlush:(id)renderer removeImage:(BOOL)removeImage hasCallback:(BOOL)hasCallback {
    @synchronized (self) {
        if (!_sentAt || CACurrentMediaTime() > self.until) return;
        _flushes++;
        [self recordEvent:[NSString stringWithFormat:@"renderer flush receiver=%p removeImage=%d hasCallback=%d generation=%lu",
            renderer, removeImage, hasCallback, (unsigned long)_flushes]];
    }
}

- (CFTimeInterval)observeSubmission:(CMSampleBufferRef)buffer {
    CFTimeInterval submittedAt = CACurrentMediaTime();
    @synchronized (self) {
        if (_foundVisible || !_sentAt || !isfinite(_targetPTS) || submittedAt > self.until ||
            (_nativeSeek && !_flushes)) return 0;
        CFArrayRef flags = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
        CMItemCount count = CMSampleBufferGetNumSamples(buffer);
        for (CMItemIndex i = 0; i < count; i++) {
            CMSampleTimingInfo timing;
            if (CMSampleBufferGetSampleTimingInfo(buffer, i, &timing) != noErr) continue;
            double pts = CMTimeGetSeconds(timing.presentationTimeStamp);
            if (!isfinite(pts) || (!_nativeSeek && fabs(pts - _targetPTS) > 0.000001)) continue;
            CFDictionaryRef attachment = SampleFlags(flags, i);
            BOOL hidden = attachment && CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_DoNotDisplay) == kCFBooleanTrue;
            if (_nativeSeek && hidden) continue;
            if (hidden && _foundHidden) continue;
            if (hidden) _foundHidden = YES;
            else _foundVisible = YES;
            CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(buffer);
            CMVideoDimensions dimensions = {0, 0};
            if (format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video) {
                dimensions = CMVideoFormatDescriptionGetDimensions(format);
            }
            [self recordEvent:[NSString stringWithFormat:
                @"%@ submittedAt=%.6f sinceSeekMs=%.2f ptsSeconds=%.9f doNotDisplay=%d flushGeneration=%lu item=%ld/%ld samplePixels=%dx%d",
                _nativeSeek ? @"first visible sample after flush" : @"target sample",
                submittedAt, (submittedAt - _sentAt) * 1000, pts, hidden, (unsigned long)_flushes, (long)i + 1, (long)count,
                dimensions.width, dimensions.height]];
            if (!hidden) {
                if (self.tracePresentation) {
                    [self recordEvent:[NSString stringWithFormat:@"target enqueue sample buffer=%p decodedImage=%p",
                        buffer, CMSampleBufferGetImageBuffer(buffer)]];
                    return submittedAt;
                }
                break;
            }
        }
        return 0;
    }
}

- (void)rendererEnqueueReturnedForSubmission:(CFTimeInterval)submittedAt enteredAt:(CFTimeInterval)enteredAt {
    CFTimeInterval returnedAt = CACurrentMediaTime();
    [self recordEvent:[NSString stringWithFormat:@"target enqueue returned submittedAt=%.6f enteredAt=%.6f returnedAt=%.6f callMs=%.2f",
        submittedAt, enteredAt, returnedAt, (returnedAt - enteredAt) * 1000]];
}

- (NSString *)targetSummary {
    @synchronized (self) {
        NSString *status = !_sentAt ? @"seek-not-dispatched" : !isfinite(_targetPTS) ? @"no-bookmark-pts" :
            _foundVisible ? @"visible-target-submitted" : _foundHidden ? @"hidden-target-only" : @"target-not-observed";
        if (_nativeSeek) status = _foundVisible ? @"post-flush-sample-observed" : _flushes ? @"no-visible-post-flush-sample" : @"flush-not-observed";
        return [NSString stringWithFormat:@"%@ result=%@ comparisonPTS=%.9f flushes=%lu",
            self.phase, status, _targetPTS, (unsigned long)_flushes];
    }
}
@end

static void RunTimelineCall(YTBoundaryTrace *trace, NSString *description, BOOL plugin, void (^action)(void)) {
    if (!trace.timeline) {
        action();
        return;
    }
    NSUInteger savedOperation = TimelineOperation, savedCall = TimelineCall;
    uintptr_t savedOwner = TimelineOwner;
    uintptr_t owner = (uintptr_t)(__bridge void *)trace;
    BOOL root = !TimelineOperation || TimelineOwner != owner;
    if (root) {
        TimelineOperation = [trace openOperation:[NSString stringWithFormat:@"origin=%@ %@", plugin ? @"plugin" : @"unattributed-player-callback", description]];
        TimelineOwner = owner;
        TimelineCall = 0;
    }
    NSUInteger call = [trace enterCall:description];
    if (call) TimelineCall = call;
    void (^observe)(NSUInteger) = root && TimelineOperation ? trace.observePicture : nil;
    if (observe) observe(TimelineOperation);
    action();
    if (call) [trace recordEvent:[NSString stringWithFormat:@"call=%lu return %@", (unsigned long)call, description]];
    TimelineOperation = savedOperation;
    TimelineCall = savedCall;
    TimelineOwner = savedOwner;
}

static CVPixelBufferRef CopyTestPicture(UIView *player, NSString **context) CF_RETURNS_RETAINED {
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    FindReadbackLayers(player.layer, layers, 0);
    if (layers.count != 1) {
        if (context) *context = @"no unique display layer";
        return NULL;
    }
    AVSampleBufferDisplayLayer *layer = (AVSampleBufferDisplayLayer *)layers.firstObject;
    id renderer = ReadObject(layer, @"sampleBufferRenderer");
    SEL copy = NSSelectorFromString(@"copyDisplayedPixelBuffer");
    for (id receiver in @[layer, renderer ?: NSNull.null]) {
        if (!TypedMethod(receiver, copy, 2, '^', 0)) continue;
        CVPixelBufferRef picture = ((CVPixelBufferRef (*)(id, SEL))objc_msgSend)(receiver, copy);
        if (context) {
            CMTimebaseRef layerClock = layer.controlTimebase;
            AVSampleBufferRenderSynchronizer *sync = SynchronizerForReceiver(renderer) ?: SynchronizerForReceiver(layer);
            CMTimebaseRef syncClock = sync.timebase;
            *context = [NSString stringWithFormat:@"layer=%p renderer=%p readback=%p pixel=%p framePixels=%zux%zu clockBase=%p media=%.7f rate=%.4f sync=%p syncClock=%p syncMedia=%.7f syncRate=%.4f",
                layer, renderer, receiver, picture, picture ? CVPixelBufferGetWidth(picture) : 0, picture ? CVPixelBufferGetHeight(picture) : 0, layerClock, layerClock ? CMTimeGetSeconds(CMTimebaseGetTime(layerClock)) : NAN,
                layerClock ? CMTimebaseGetEffectiveRate(layerClock) : NAN, sync, syncClock,
                syncClock ? CMTimeGetSeconds(CMTimebaseGetTime(syncClock)) : NAN,
                syncClock ? CMTimebaseGetEffectiveRate(syncClock) : NAN];
        }
        if (picture) return picture;
    }
    if (context && !*context) *context = [NSString stringWithFormat:@"layer=%p renderer=%p no readback", layer, renderer];
    return NULL;
}

static NSData *StepPictureSignature(CVPixelBufferRef picture) {
    static CIContext *context;
    static CGColorSpaceRef colorSpace;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
        colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    });
    CIImage *image = [CIImage imageWithCVPixelBuffer:picture];
    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return nil;

    enum { Width = 64, Height = 36, Stride = Width * 4 };
    uint8_t thumbnail[Height * Stride] = {};
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
    image = [image imageByApplyingTransform:CGAffineTransformMakeScale(Width / extent.size.width, Height / extent.size.height)];
    [context render:image toBitmap:thumbnail rowBytes:Stride bounds:CGRectMake(0, 0, Width, Height)
        format:kCIFormatBGRA8 colorSpace:colorSpace];
    uint64_t layout[] = {CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture), CVPixelBufferGetPixelFormatType(picture)};
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(thumbnail, sizeof(thumbnail), hash);
    NSMutableData *signature = [NSMutableData dataWithBytes:layout length:sizeof(layout)];
    [signature appendBytes:hash length:sizeof(hash)];
    return signature;
}

static NSString *RecognizeTestNumber(VNImageRequestHandler *handler) {
    VNRecognizeTextRequest *text = [VNRecognizeTextRequest new];
    text.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    text.usesLanguageCorrection = NO;
    text.regionOfInterest = CGRectMake(0.22, 0.30, 0.56, 0.40);
    if (![handler performRequests:@[text] error:NULL]) return @"unreadable";
    NSMutableSet<NSString *> *labels = [NSMutableSet set];
    NSCharacterSet *other = [NSCharacterSet.decimalDigitCharacterSet invertedSet];
    for (VNRecognizedTextObservation *observation in text.results) {
        VNRecognizedText *top = [observation topCandidates:1].firstObject;
        NSString *label = top.string;
        if (top.confidence >= 0.6 && label.length == 4 &&
            [label rangeOfCharacterFromSet:other].location == NSNotFound) [labels addObject:label];
    }
    return labels.count == 1 ? labels.anyObject : @"unreadable";
}

static NSString *ReadTestNumber(CVPixelBufferRef picture) {
    return RecognizeTestNumber([[VNImageRequestHandler alloc] initWithCVPixelBuffer:picture options:@{}]);
}

static CGRect SafeBoundsWithClearance(UIWindow *window, CGFloat horizontal, CGFloat vertical) {
    UIEdgeInsets safe = window.safeAreaInsets;
    return UIEdgeInsetsInsetRect(window.bounds, UIEdgeInsetsMake(safe.top + vertical, safe.left + horizontal,
        safe.bottom + vertical, safe.right + horizontal));
}

static CGRect SafeBounds(UIWindow *window) {
    return SafeBoundsWithClearance(window, 8, 8);
}

static CGRect DockingBounds(UIWindow *window) {
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat vertical = MAX(safe.top, safe.bottom) + 2;
    BOOL landscape = CGRectGetWidth(window.bounds) > CGRectGetHeight(window.bounds);
    CGFloat left = landscape ? safe.left + 30 : MAX(16, safe.left + 2);
    CGFloat right = landscape ? safe.right + 30 : MAX(16, safe.right + 2);
    return UIEdgeInsetsInsetRect(window.bounds,
        UIEdgeInsetsMake(vertical, left, vertical, right));
}

static const CFTimeInterval StepClockQuietTime = 0.45;

static BOOL ClockIsStill(double clock, CFTimeInterval now, double *anchor, CFTimeInterval *since) {
    if (!isfinite(clock) || !isfinite(*anchor) || fabs(clock - *anchor) >= 0.001) {
        *anchor = clock;
        *since = now;
        return NO;
    }
    return now - *since >= StepClockQuietTime;
}

#import "PanelUI.inc"

// Geometry exported from the YTPanel layout editor, in UIKit points.
static NSString *const PanelOriginKey = @"YTTimeProbe.PanelOrigin.v1";

static UIView *LayoutBackground(UIColor *color, CGFloat radius) {
    UIView *view = [UIView new];
    view.userInteractionEnabled = NO;
    view.backgroundColor = color;
    view.layer.cornerRadius = radius;
    return view;
}

static void PlaceLayoutView(UIView *parent, UIView *view, CGRect frame) {
    view.frame = frame;
    [parent addSubview:view];
}

static UIButton *LayoutButton(NSString *symbol, NSString *label, id target, SEL selector) {
    YTPanelButton *button = [[YTPanelButton alloc] initWithFrame:CGRectZero];
    button.fallbackSymbol = symbol;
    button.pointSize = 17;
    button.tintColor = UIColor.whiteColor;
    SetPanelButtonState(button, NO, label);
    if (selector) [button addTarget:target action:selector forControlEvents:UIControlEventTouchUpInside];
    return button;
}

static UIView *PanelCaptionRow(NSDictionary *item, UILabel *label) {
    ConfigurePanelLabel(label, item);
    label.font = [UIFont monospacedDigitSystemFontOfSize:[item[@"pointSize"] doubleValue] weight:TextWeight(item[@"weight"])];
    label.adjustsFontSizeToFitWidth = NO;
    label.numberOfLines = 1;
    UIView *row = [[UIView alloc] initWithFrame:LayerFrame(item)];
    row.userInteractionEnabled = NO;
    [row addSubview:label];
    return row;
}

static void SetPanelFPS(UILabel *label, NSString *text) {
    if (!label.superview) return;
    label.text = text;
    [label sizeToFit];
    label.frame = (CGRect){CGPointZero, label.bounds.size};
    CGRect rowFrame = label.superview.frame;
    rowFrame.size = label.bounds.size;
    label.superview.frame = rowFrame;
}

static CAGradientLayer *ClipFadeMask(CGRect bounds, BOOL vertical, CGFloat start) {
    CAGradientLayer *mask = [CAGradientLayer layer];
    mask.frame = bounds;
    mask.startPoint = CGPointZero;
    mask.endPoint = vertical ? CGPointMake(0, 1) : CGPointMake(1, 0);
    mask.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
    mask.locations = @[@(start), @1];
    return mask;
}


static UIView *ClipHeaderShade(NSDictionary *page) {
    CGFloat opacity = Number(page[@"clipHeaderTintOpacity"], 0.5, 0, 1);
    CGFloat range = [page[@"clipHeaderRange"] doubleValue];
    CGFloat half = Number(page[@"clipHeaderHalfPoint"], range / 2, 0.01, range - 0.01);
    UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, [page[@"width"] doubleValue], range)];
    view.userInteractionEnabled = NO;
    CAGradientLayer *shade = [CAGradientLayer layer];
    shade.frame = view.bounds;
    shade.colors = ClipHeaderTintColors(opacity, log(0.5) / log(half / range), 1);
    [view.layer addSublayer:shade];
    return view;
}

static UILabel *ClipBadgeLabel(NSString *text, UIFont *font, CGRect frame) {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.text = text;
    label.textColor = UIColor.whiteColor;
    label.font = font;
    label.lineBreakMode = NSLineBreakByClipping;
    return label;
}

static UIView *ClipTextBadge(NSString *text, CGRect frame, CGFloat rightEdge, NSDictionary *item,
                             NSUInteger lines, BOOL trailing) {
    NSDictionary *style = item[@"badge"];
    UIFont *font = [UIFont systemFontOfSize:[item[@"pointSize"] doubleValue] weight:TextWeight(item[@"weight"])];
    CGFloat padding = [style[@"padding"] doubleValue];
    CGFloat top = [style[@"paddingTop"] doubleValue], bottom = [style[@"paddingBottom"] doubleValue];
    CGFloat maximum = trailing ? rightEdge : rightEdge - CGRectGetMinX(frame);
    CGFloat natural = ceil([text sizeWithAttributes:@{NSFontAttributeName:font}].width);
    CGFloat target = [style[@"auto"] boolValue] ? natural + 2 * padding : frame.size.width;
    frame.size.width = MIN(maximum, target);
    CGFloat textWidth = MAX(1,frame.size.width-2*padding);
    CGFloat lineHeight = MAX(ceil(font.lineHeight),frame.size.height-top-bottom);
    UILabel *label = ClipBadgeLabel(text,font,CGRectZero);
    label.textColor = HexColor(item[@"color"]);
    label.numberOfLines = lines;
    label.lineBreakMode = lines == 1 ? NSLineBreakByClipping : NSLineBreakByWordWrapping;
    CGFloat required = [text boundingRectWithSize:CGSizeMake(textWidth,CGFLOAT_MAX)
        options:NSStringDrawingUsesLineFragmentOrigin attributes:@{NSFontAttributeName:font} context:nil].size.height;
    NSUInteger used = lines == 2 && natural > textWidth ? 2 : 1;
    frame.size.height = lineHeight * used + top + bottom;
    if (trailing) frame.origin.x = rightEdge - frame.size.width;
    UIView *badge = LayoutBackground([UIColor colorWithWhite:0 alpha:[style[@"opacity"] doubleValue]],[style[@"radius"] doubleValue]);
    badge.frame = frame;
    badge.alpha = Number(item[@"opacity"],1,0,1);
    badge.clipsToBounds = YES;
    label.frame = CGRectMake(padding,top,textWidth,lineHeight*used);
    if (!trailing && ((lines == 1 && natural > textWidth) || required > CGRectGetHeight(label.frame) + 0.5)) {
        CALayer *mask = [CALayer layer];
        mask.frame = label.bounds;
        if (used > 1) {
            CALayer *firstLine = [CALayer layer];
            firstLine.frame = CGRectMake(0,0,textWidth,lineHeight);
            firstLine.backgroundColor = UIColor.blackColor.CGColor;
            [mask addSublayer:firstLine];
        }
        CAGradientLayer *lastLine = ClipFadeMask(CGRectMake(0,0,textWidth,lineHeight),NO,MAX(0,1-12/textWidth));
        lastLine.frame = CGRectMake(0,lineHeight*(used-1),textWidth,lineHeight);
        [mask addSublayer:lastLine];
        label.layer.mask = mask;
    }
    [badge addSubview:label];
    return badge;
}


#include "ClipSwipe.inc"
#include "EdgePanelLayout.inc"
@interface YTEdgePanelBridge : NSObject
- (instancetype)initWithLayoutData:(NSData *)data activate:(void (^)(NSString *))activate;
- (UIViewController *)makeController;
- (void)updateWithState:(NSDictionary *)state;
- (BOOL)containsPoint:(CGPoint)point viewport:(CGSize)viewport;
- (void)requestEndpointChoice:(void (^)(BOOL))choice;
- (void)showSuccess:(NSString *)key;
- (void)reveal;
- (void)resetDocking;
- (void)dismissWithCompletion:(void (^)(void))completion;
@end

@interface YTGlassPanelBridge : NSObject
- (instancetype)initWithLayout:(NSDictionary *)layout activate:(void (^)(NSString *, NSString *))activate;
- (UIViewController *)makeController;
- (void)updateWithState:(NSDictionary *)state rows:(NSArray *)rows;
- (void)requestEndpointChoice:(void (^)(BOOL))choice;
@end

@interface YTNativeLibraryPreview : NSObject
+ (UIViewController *)makeFloatingClipListWithRows:(NSArray<UIView *> *)rows indices:(NSArray<NSNumber *> *)indices
    top:(CGFloat)top bottom:(CGFloat)bottom stride:(CGFloat)stride deleted:(void (^)(NSNumber *))deleted
    renamed:(void (^)(NSNumber *))renamed scrollReady:(void (^)(UIScrollView *))scrollReady;
@end


@interface YTPanelTouchObserver : UIGestureRecognizer
@property (nonatomic, copy) void (^observeTouch)(BOOL active);
@end

@implementation YTPanelTouchObserver {
    NSUInteger _touchCount;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _touchCount += touches.count;
    if (self.observeTouch) self.observeTouch(YES);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _touchCount -= MIN(_touchCount, touches.count);
    if (!_touchCount) {
        if (self.observeTouch) self.observeTouch(NO);
        self.state = UIGestureRecognizerStateFailed;
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
- (void)reset { [super reset]; _touchCount = 0; }
@end

static NSData *ClipCoverImage(UIView *playerView) {
    CVPixelBufferRef picture = CopyTestPicture(playerView, NULL);
    if (!picture) return nil;
    CIImage *image = [CIImage imageWithCVPixelBuffer:picture];
    CGRect extent = image.extent;
    NSData *data = nil;
    if (!CGRectIsEmpty(extent) && !CGRectIsInfinite(extent)) {
        CGFloat scale = MIN(1, MIN(640 / extent.size.width, 360 / extent.size.height));
        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
        static CIContext *context;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}]; });
        CGImageRef preview = [context createCGImage:image fromRect:CGRectIntegral(image.extent)];
        if (preview) {
            data = UIImageJPEGRepresentation([UIImage imageWithCGImage:preview], 0.90);
            CGImageRelease(preview);
        }
    }
    CVPixelBufferRelease(picture);
    return data;
}

static NSString *const ClipKey = @"YTTimeProbe.TimeClips.v1";

static double ReadClipNumber(NSDictionary *clip, NSString *key, BOOL positiveOnly) {
    id value = clip[key];
    if (![value isKindOfClass:NSNumber.class]) return NAN;
    double seconds = [value doubleValue];
    return isfinite(seconds) && seconds >= 0 && (!positiveOnly || seconds > 0) ? seconds : NAN;
}
static const double ArrivalTolerance = 0.002;

typedef struct {
    double start, end, startDuration, endDuration;
    BOOL hasStartPTS, hasEndPTS, usePictureNumbers;
} YTPlaybackRange;

static YTPlaybackRange SavedPlaybackRange(NSDictionary *record) {
    double start = ReadClipNumber(record, @"start", NO);
    double end = ReadClipNumber(record, @"end", YES);
    if (!isfinite(start) || !isfinite(end) || end <= start) {
        return (YTPlaybackRange){NAN, NAN, NAN, NAN, NO, NO, NO};
    }
    double startPTS = ReadClipNumber(record, @"startPTS", NO);
    double endPTS = ReadClipNumber(record, @"endPTS", NO);
    double resolvedStart = isfinite(startPTS) ? startPTS : start;
    double resolvedEnd = isfinite(endPTS) ? endPTS : end;
    if (resolvedStart >= resolvedEnd) return (YTPlaybackRange){start, end, NAN, NAN, NO, NO, NO};
    return (YTPlaybackRange){resolvedStart, resolvedEnd, ReadClipNumber(record, @"startFrameDuration", YES),
        ReadClipNumber(record, @"endFrameDuration", YES), isfinite(startPTS), isfinite(endPTS), NO};
}

@interface YTTimeStepPanel : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *playerView;
@property (nonatomic, weak) UIViewController *controller;
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, strong) NSMutableString *log;
@property (nonatomic, strong) NSTimer *timer, *loopTimer;
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UILabel *result;
@property (nonatomic, strong) UIButton *back;
@property (nonatomic, strong) UIButton *forward;
@property (nonatomic, strong) UIButton *transportButton;
@property (nonatomic, strong) UILabel *clipListLabel;
@property (nonatomic, strong) UIScrollView *clipScroll;
@property (nonatomic, weak) UIScrollView *nativeClipScroll;
@property (nonatomic, strong) UIViewController *nativeClipHost;
@property (nonatomic, strong) UIViewController *glassHost;
@property (nonatomic, strong) YTGlassPanelBridge *glassBridge;
@property (nonatomic, strong) UIViewController *edgeHost;
@property (nonatomic, strong) YTEdgePanelBridge *edgeBridge;
@property (nonatomic, weak) UIWindow *captureWindow;
@property (nonatomic, weak) UIView *launcherControls;
@property (nonatomic) BOOL edgePanelPresented;
@property (nonatomic, copy) NSArray *glassRows;
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *glassRecords;
@property (nonatomic) BOOL glassClipsReady, glassStepsReady;
@property (nonatomic, strong) UIStackView *clipRows;
@property (nonatomic, strong) UIView *clipPage, *surface;
@property (nonatomic, strong) UIControl *wakeShield;
@property (nonatomic, strong) UILabel *clipPageTitle;
@property (nonatomic, strong) UIButton *clipSearchButton, *endpointButton;
@property (nonatomic, copy) NSArray<NSDictionary *> *shownClips;
@property (nonatomic, copy) NSString *clipQuery;
@property (nonatomic, strong) NSMutableArray<UIButton *> *clipActions;
@property (nonatomic) BOOL showingClipPage;
@property (nonatomic) BOOL compactMode;
@property (nonatomic, strong) UIView *compactContents;
@property (nonatomic, strong) UIButton *compactTransport, *compactBack, *compactForward, *keepVisibleButton;
@property (nonatomic, strong) UIButton *originButton, *compactOriginButton, *compactJumpStart;
@property (nonatomic, strong) NSMutableArray<UIButton *> *clipStepActions, *clipTransportActions;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIButton *> *clipRepeatActions;
@property (nonatomic, copy) NSString *playingSavedClipID;
@property (nonatomic, strong) NSMutableArray<UIButton *> *clipManagementActions;
@property (nonatomic, weak) id playbackSession;
@property (nonatomic, strong) UIView *contents;
@property (nonatomic, strong) UILabel *range;
@property (nonatomic, strong) UIButton *mark, *jumpStart, *jumpEnd, *clear, *playRangeOnce, *loop, *save, *clips;
@property (nonatomic, strong) UIButton *testNumbers;
@property (nonatomic, strong) YTBoundaryTrace *boundaryTrace;
@property (nonatomic, copy) NSArray *boundaryReceivers;
@property (nonatomic) NSUInteger boundaryRun;
@property (nonatomic, strong) NSTimer *timelineTimer;
@property (nonatomic) double timelineClock;
@property (nonatomic) CFTimeInterval timelineSampledAt, timelineTickAt, timelineDeadline;
@property (nonatomic) NSUInteger timelineInFlight;
@property (nonatomic) CMTime candidatePTS;
@property (nonatomic) NSInteger candidateNumber;
@property (nonatomic, copy) NSData *candidateDigest;
@property (nonatomic) NSUInteger candidateTrial;
@property (nonatomic) BOOL candidateBusy, bookmarkAudit, bookmarkJumpActive;
@property (nonatomic) NSUInteger bookmarkJump;
@property (nonatomic, strong) CADisplayLink *comparisonLink;
@property (nonatomic) NSUInteger comparisonTicks;
@property (nonatomic) CFTimeInterval comparisonRequested, comparisonSeekAt;
@property (nonatomic, copy) NSString *comparisonBadge;
@property (nonatomic, strong) YTPictureSamples *bookmarkSamples;
@property (nonatomic, weak) id bookmarkVideo;
@property (nonatomic, copy) NSArray *bookmarkReceivers;
@property (nonatomic) BOOL pictureMarkMode, markingPicture, pictureUsesRecordedTime;
@property (nonatomic) double pictureFPS;
@property (nonatomic, strong) dispatch_group_t pictureWork;
@property (nonatomic, copy) NSString *lastDiagnosis;
@property (nonatomic, copy) NSString *lastGate;
@property (nonatomic) NSUInteger seekToken;
@property (nonatomic) BOOL seeking;
- (instancetype)initWithPlayerView:(UIView *)view controller:(UIViewController *)controller videoID:(NSString *)videoID;
- (void)startNear:(CGRect)launcherFrame;
- (void)installGlassPanelIn:(UIViewController *)owner;
- (void)installEdgePanelIn:(UIViewController *)owner;
- (void)toggleEdgePanel;
- (void)publishEdgePanel;
- (void)activateEdgeControl:(NSString *)action;
- (void)showClips;
- (void)hideClips;
- (void)dismissClipList;
- (void)exportLog;
- (void)toggleKeepVisible;
- (UIViewController *)panelPresenter;
- (void)publishGlassPanel;
- (BOOL)canOperateOnSavedClip;
- (void)loadGlassClipRecords:(NSArray<NSDictionary *> *)records;
- (void)activateGlassControl:(NSString *)action row:(NSString *)row;
- (void)activateGlassClip:(NSDictionary *)record action:(NSString *)action;
- (UIView *)popoverAnchorFor:(UIView *)anchor rect:(CGRect *)rect;
- (void)considerPlayer:(UIView *)player inWindow:(UIWindow *)window;
- (void)close;
- (void)observeNativeSeekFrom:(UIViewController *)controller target:(double)target source:(int)source;
- (void)observeTransportChangeFrom:(id)receiver playing:(BOOL)playing;
- (void)observeNativeTransportForPlayer:(UIViewController *)player state:(int)state;
@end

static __weak YTTimeStepPanel *VisibleTimePanel;
static NSString *LastFrameStepPanelLog;

static int FrameStepTransportState(UIViewController *player) {
    if (!player) return -1;
    int native = NativePlaybackState(NativeControlForPlayer(player));
    if (native >= 0) return native;
    id video = ReadObject(player, @"activeVideo");
    for (id owner in @[player, video ?: player]) {
        if (ReadFlag(owner, @"isPaused") == 1 || ReadFlag(owner, @"isPlaybackPaused") == 1) return 0;
    }
    int playing = ReadFlag(player, @"isPlaying");
    return playing >= 0 ? playing : ReadFlag(video, @"isPlaying");
}

static void UpdatePanelFromNativeControl(UIViewController *player, UIControl *control, int state) {
    if (player && NativeControlForPlayer(player) == control) {
        [VisibleTimePanel observeNativeTransportForPlayer:player state:state];
    }
}

static BOOL PanelPlayerIsFloating(UIView *player, UIViewController *controller) {
    Class floating = NSClassFromString(@"YTWatchFloatingMiniplayerViewController");
    if (!floating) return NO;
    for (UIViewController *parent = controller; parent; parent = parent.parentViewController) {
        if ([parent isKindOfClass:floating]) return YES;
    }
    for (UIResponder *node = player; node; node = node.nextResponder) {
        if ([node isKindOfClass:floating]) return YES;
    }
    return NO;
}

static UIView *FindPanelPlayer(UIView *view, NSString *videoID, NSUInteger depth) {
    if (!view || view.hidden || view.alpha < 0.01 || depth > 22) return nil;
    if ([view isKindOfClass:PlayerViewClass]) {
        UIViewController *controller = PlayerController(view);
        if ([videoID isEqualToString:VideoID(controller)] &&
            ReadObject(controller, @"activeVideo") && !IsLive(controller)) return view;
        return nil;
    }
    for (UIView *child in view.subviews.reverseObjectEnumerator) {
        UIView *player = FindPanelPlayer(child, videoID, depth + 1);
        if (player) return player;
    }
    return nil;
}

NSString *YTShelfWatchLocation(UIWindow *window, NSString *videoID) {
    UIView *player = FindPanelPlayer(window, videoID, 0);
    if (!player) {
        for (UIWindow *peer in window.windowScene.windows) {
            if (peer == window) continue;
            player = FindPanelPlayer(peer, videoID, 0);
            if (player) break;
        }
    }
    if (!player) return nil;

    UIViewController *controller = PlayerController(player);
    NSMutableArray<NSString *> *controllers = [NSMutableArray array];
    for (UIViewController *parent = controller; parent && controllers.count < 12; parent = parent.parentViewController)
        [controllers addObject:NSStringFromClass(parent.class)];
    NSMutableArray<NSString *> *views = [NSMutableArray array];
    for (UIView *parent = player; parent && views.count < 16; parent = parent.superview)
        [views addObject:NSStringFromClass(parent.class)];
    UIWindow *playerWindow = player.window;
    return [NSString stringWithFormat:@"miniplayer=%d hostWindow=%d level=%.0f key=%d size=%.0fx%.0f controllers=[%@] views=[%@]",
        PanelPlayerIsFloating(player, controller), playerWindow == window, playerWindow.windowLevel,
        playerWindow.isKeyWindow, player.bounds.size.width, player.bounds.size.height,
        [controllers componentsJoinedByString:@" > "], [views componentsJoinedByString:@" > "]];
}

@implementation YTTimeStepPanel {
    double _clockAnchor;
    CFTimeInterval _clockStillSince;
    double _firstMark, _lastMark, _settledTarget;
    double _originClock, _originPTS, _originFrameDuration, _undoMarkClock;
    BOOL _undoWasStart, _foldFromBottom;
    NSData *_undoPreviousCover;
    double _firstBookmarkPTS, _lastBookmarkPTS, _firstBookmarkDuration, _lastBookmarkDuration;
    NSData *_firstBookmarkImage, *_lastBookmarkImage, *_firstClipCover;
    NSInteger _firstBookmarkNumber, _lastBookmarkNumber;
    NSInteger _firstNumber, _lastNumber;
    BOOL _looping, _rangeStarting, _repeatRange, _rangeUsesPictureEnd;
    YTPlaybackRange _playingRange;
    CFTimeInterval _loopResumedAt, _loopLastProgressAt;
    double _loopClock, _rangePauseAt;
    CFTimeInterval _rangeClockReadAt;
    NSUInteger _rangeSession, _rangePass;
    AVSampleBufferRenderSynchronizer *_rangeSynchronizer;
    id _rangeBoundaryObserver, _rangeRateObserver;
    AVSampleBufferRenderSynchronizer *_rewindSynchronizer;
    id _rewindObserver;
    YTRewindTrace *_rewindProbe;
    __weak id _rewindProbeRenderer;
    NSArray *_stepAuditReceivers;
    BOOL _lightRewindSampling, _observeNativeSeek, _refreshSampling;
    BOOL _stepAwaitingSettledClock, _serialStepNeedsBaseline, _serialStepWorkerBusy;
    NSUInteger _serialStepToken;
    double _serialStepTarget, _serialStepTolerance;
    CFTimeInterval _serialStepStarted;
    NSData *_serialStepBaseline, *_serialStepCandidate;
    __weak id _serialStepRenderer;
    CADisplayLink *_serialStepLink;
    CADisplayLink *_seekReadbackLink;
    CFTimeInterval _seekReadbackStart;
    NSUInteger _seekReadbackIndex, _readbackConversions, _readbackRecognition;
    NSUInteger _nativeSeekSequence;
    CFTimeInterval _lastNativeSeekAt;
    double _lastNativeSeekTarget;
    double _sampleInterval, _sampleHold;
    NSTimer *_idleTimer;
    BOOL _closing, _keepVisible, _changingSize, _mainFolded;
    CFTimeInterval _missingPlaybackSince, _transportEventTime;
    BOOL _transportEventPlaying, _initialTransportSampling;
    int _initialNativeTransportState;
    NSInteger _displayedMarkStage;
    NSUInteger _markFeedbackGeneration;
    CGSize _lastWindowSize;
    uintptr_t _edgeSessionIdentity;
    NSData *_edgeOriginCover;
    double _edgeSavedStart, _edgeSavedEnd;
    BOOL _edgeSaveFeedbackPending;
}
- (instancetype)initWithPlayerView:(UIView *)view controller:(UIViewController *)controller videoID:(NSString *)videoID {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.playerView = view;
    self.controller = controller;
    self.videoID = videoID;
    self.playbackSession = ReadObject(controller, @"activeVideo");
    _lightRewindSampling = YES;
    _clockAnchor = _firstMark = _lastMark = _settledTarget = NAN;
    _originClock = _originPTS = _originFrameDuration = _undoMarkClock = NAN;
    [self resetBookmarkMetadata];
    _firstNumber = _lastNumber = -1;
    _edgeSavedStart = _edgeSavedEnd = NAN;
    self.log = [NSMutableString stringWithFormat:@"YTFrameStep 0.3.35 · edge panel\nYouTube %@ · iOS %@\n",
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"], UIDevice.currentDevice.systemVersion];
    self.pictureWork = dispatch_group_create();
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOffset = CGSizeZero;
    self.layer.shadowOpacity = 0.26;
    self.surface = [UIView new];
    self.surface.layer.cornerCurve = kCACornerCurveContinuous;
    self.surface.clipsToBounds = YES;
    [self addSubview:self.surface];
    self.status = [UILabel new];
    self.status.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.status.textColor = UIColor.whiteColor;
    self.status.adjustsFontSizeToFitWidth = YES;
    self.status.minimumScaleFactor = 0.6;
    self.status.lineBreakMode = NSLineBreakByClipping;
    self.result = [UILabel new];
    self.back = LayoutButton(@"backward.fill", @"后退一步", self, @selector(stepBack));
    self.forward = LayoutButton(@"forward.fill", @"前进一步", self, @selector(stepForward));
    self.transportButton = LayoutButton(@"play.fill", @"播放", self, @selector(toggleTransport));
    self.range = [UILabel new];
    self.range.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.range.textColor = UIColor.whiteColor;
    self.range.adjustsFontSizeToFitWidth = YES;
    [self.range.heightAnchor constraintEqualToConstant:16].active = YES;
    self.mark = LayoutButton(@"bookmark", @"记时间", self, @selector(markTime));
    self.jumpStart = LayoutButton(@"arrowshape.turn.up.backward.fill", @"跳始", self, @selector(goStart));
    self.originButton = LayoutButton(@"mappin", @"标记原点", self, @selector(toggleOrigin));
    self.jumpEnd = LayoutButton(@"forward.end.fill", @"跳终", self, @selector(goEnd));
    self.clear = LayoutButton(@"trash.fill", @"清标签", self, @selector(clearMarks));
    self.playRangeOnce = LayoutButton(@"play.rectangle.fill", @"播片段", self, @selector(playRangeOnceTapped));
    self.loop = LayoutButton(@"repeat", @"区间循环", self, @selector(toggleLoop));
    self.save = LayoutButton(@"video.fill.badge.plus", @"保存片段", self, @selector(saveClip));
    self.clips = LayoutButton(@"chevron.forward", @"打开片段列表", self, @selector(showClips));
    self.clipListLabel = [UILabel new];
    self.clipListLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    self.clipListLabel.textColor = UIColor.whiteColor;
    UIButton *close = LayoutButton(@"xmark.circle.fill", @"关闭面板", self, @selector(close));
    UIButton *collapse = LayoutButton(@"arrow.up.forward.and.arrow.down.backward.square", @"简易面板", self, @selector(toggleCompactPanel));
    UIButton *export = LayoutButton(@"square.and.arrow.up", @"导出日志", self, @selector(exportLog));
    self.keepVisibleButton = LayoutButton(@"sun.max", @"持续显示", self, @selector(toggleKeepVisible));
    self.keepVisibleButton.accessibilityValue = @"关";
    self.clipListLabel.textAlignment = NSTextAlignmentRight;
    self.clipListLabel.adjustsFontSizeToFitWidth = YES;
    self.clipListLabel.minimumScaleFactor = 0.65;
    self.contents = [UIView new];
    [self.surface addSubview:self.contents];
    UIView *fps = PanelCaptionRow(PanelItem(@"main", @"帧率"), self.status);
    objc_setAssociatedObject(fps,&MainLayoutRoleKey,@"帧率",OBJC_ASSOCIATION_COPY_NONATOMIC);
    [self.contents addSubview:fps];
    UIButton *fold = LayoutButton(@"chevron.compact.up", @"收起主面板", self, @selector(toggleMainFold));
    PlaceConfiguredButton(self.contents, fold, @"main", @"展开／收起主面板", 0);
    UIButton *endpoint = LayoutButton(@"viewfinder", @"更新片段端点", self, @selector(updateMarkedEndpoint:));
    self.endpointButton = endpoint;
    PlaceConfiguredButton(self.contents, endpoint, @"main", @"更新片段端点", 0);
    PlaceConfiguredButton(self.contents, self.keepVisibleButton, @"main", @"持续显示", 0);
    PlaceConfiguredButton(self.contents, collapse, @"main", @"进入小面板", 0);
    PlaceConfiguredButton(self.contents, close, @"main", @"关闭", 0);
    PlaceConfiguredButton(self.contents, self.back, @"main", @"后退", 0);
    PlaceConfiguredButton(self.contents, self.transportButton, @"main", @"播放／暂停", 0);
    PlaceConfiguredButton(self.contents, self.forward, @"main", @"前进", 0);
    PlaceConfiguredButton(self.contents, self.jumpStart, @"main", @"跳始", 0);
    PlaceConfiguredButton(self.contents, self.originButton, @"main", @"原点", 0);
    PlaceConfiguredButton(self.contents, self.mark, @"main", @"标记", 0);
    PlaceConfiguredButton(self.contents, self.playRangeOnce, @"main", @"播放片段", 0);
    PlaceConfiguredButton(self.contents, self.loop, @"main", @"循环片段", 0);
    PlaceConfiguredButton(self.contents, self.save, @"main", @"保存片段", 0);
    PlaceConfiguredButton(self.contents, self.clear, @"main", @"清标签", 0);
    PlaceConfiguredButton(self.contents, export, @"main", @"导出日志", 0);
    PlaceConfiguredButton(self.contents, self.clips, @"main", @"列表入口", 0);

    self.clipPage = [UIView new];
    self.clipPage.hidden = YES;
    [self.surface addSubview:self.clipPage];
    self.clipScroll = [UIScrollView new];
    [self.clipScroll.panGestureRecognizer addTarget:self action:@selector(closeClipSwipesOnScroll:)];
    self.clipScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    NSDictionary *clipLayout = PanelPage(@"clips");
    CGRect clipCoverFrame = LayerFrame(PanelItem(@"clips", @"封面占位"));
    self.clipScroll.contentInset = UIEdgeInsetsMake(clipCoverFrame.origin.y, 0, [clipLayout[@"clipCoverBottom"] doubleValue], 0);
    self.clipScroll.layer.cornerRadius = [clipLayout[@"radius"] doubleValue];
    self.clipScroll.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipScroll.clipsToBounds = YES;
    self.clipRows = [UIStackView new];
    self.clipRows.axis = UILayoutConstraintAxisVertical;
    self.clipRows.spacing = [clipLayout[@"clipCoverGap"] doubleValue];
    self.clipRows.translatesAutoresizingMaskIntoConstraints = NO;
    [self.clipScroll addSubview:self.clipRows];
    [NSLayoutConstraint activateConstraints:@[
        [self.clipRows.topAnchor constraintEqualToAnchor:self.clipScroll.contentLayoutGuide.topAnchor],
        [self.clipRows.bottomAnchor constraintEqualToAnchor:self.clipScroll.contentLayoutGuide.bottomAnchor],
        [self.clipRows.leadingAnchor constraintEqualToAnchor:self.clipScroll.contentLayoutGuide.leadingAnchor],
        [self.clipRows.trailingAnchor constraintEqualToAnchor:self.clipScroll.contentLayoutGuide.trailingAnchor],
        [self.clipRows.widthAnchor constraintEqualToAnchor:self.clipScroll.frameLayoutGuide.widthAnchor]
    ]];
    [self.clipPage addSubview:self.clipScroll];
    [self.clipPage addSubview:ClipHeaderShade(clipLayout)];
    UIButton *listClose = LayoutButton(@"xmark.circle.fill", @"关闭片段列表", self, @selector(dismissClipList));
    UIButton *search = LayoutButton(@"magnifyingglass", @"搜索片段", self, @selector(searchClips:));
    self.clipSearchButton = search;
    self.clipPageTitle = [UILabel new];
    NSDictionary *title = PanelItem(@"clips", @"片段数");
    ConfigurePanelLabel(self.clipPageTitle, title);
    self.clipPageTitle.adjustsFontSizeToFitWidth = YES;
    PlaceLayoutView(self.clipPage, self.clipPageTitle, LayerFrame(title));
    PlaceConfiguredButton(self.clipPage, listClose, @"clips", @"关闭", 0);
    PlaceConfiguredButton(self.clipPage, search, @"clips", @"搜索片段", 0);

    self.compactContents = [UIView new];
    self.compactContents.hidden = YES;
    [self.surface addSubview:self.compactContents];
    self.compactOriginButton = LayoutButton(@"mappin", @"标记原点", self, @selector(toggleOrigin));
    PlaceConfiguredButton(self.compactContents, self.compactOriginButton, @"compact", @"原点", 0);
    self.compactJumpStart = LayoutButton(@"arrowshape.turn.up.backward.fill", @"跳始", self, @selector(goStart));
    PlaceConfiguredButton(self.compactContents, self.compactJumpStart, @"compact", @"跳始", 0);
    self.compactBack = LayoutButton(@"backward.fill", @"后退一步", self, @selector(stepBack));
    PlaceConfiguredButton(self.compactContents, self.compactBack, @"compact", @"后退", 0);
    self.compactTransport = LayoutButton(@"play.fill", @"播放", self, @selector(toggleTransport));
    PlaceConfiguredButton(self.compactContents, self.compactTransport, @"compact", @"播放／暂停", 0);
    self.compactForward = LayoutButton(@"forward.fill", @"前进一步", self, @selector(stepForward));
    PlaceConfiguredButton(self.compactContents, self.compactForward, @"compact", @"前进", 0);
    UIButton *expand = LayoutButton(@"arrow.down.backward.and.arrow.up.forward.square", @"展开主面板", self, @selector(toggleCompactPanel));
    UIButton *compactClose = LayoutButton(@"xmark.circle.fill", @"关闭面板", self, @selector(close));
    PlaceConfiguredButton(self.compactContents, expand, @"compact", @"返回主面板", 0);
    PlaceConfiguredButton(self.compactContents, compactClose, @"compact", @"关闭", 0);
    self.wakeShield = [[UIControl alloc] initWithFrame:self.bounds];
    self.wakeShield.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.wakeShield.hidden = YES;
    self.wakeShield.accessibilityLabel = @"唤醒面板";
    [self.wakeShield addTarget:self action:@selector(finishWakeTouch)
        forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self addSubview:self.wakeShield];
    UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
    drag.delegate = self;
    [self addGestureRecognizer:drag];
    [self.clipScroll.panGestureRecognizer requireGestureRecognizerToFail:drag];
    YTPanelTouchObserver *touch = [YTPanelTouchObserver new];
    touch.delegate = self;
    touch.cancelsTouchesInView = NO;
    touch.delaysTouchesBegan = NO;
    touch.delaysTouchesEnded = NO;
    __weak typeof(self) weakSelf = self;
    touch.observeTouch = ^(BOOL active) { [weakSelf panelTouchActive:active]; };
    [self addGestureRecognizer:touch];
    return self;
}

- (void)note:(NSString *)message {
    [self.log appendFormat:@"%.3f %@\n", CACurrentMediaTime(), message];
}

- (void)toggleTestNumbers {
    self.testNumbers.selected = !self.testNumbers.selected;
    [self note:self.testNumbers.selected ? @"test number diagnostics enabled" : @"test number diagnostics disabled"];
    self.result.text = self.testNumbers.selected ? @"请仅对四位编号测试视频开启" : @"编号探查已关闭";
}

- (void)captureNumber:(NSString *)moment {
    [self captureNumber:moment completion:nil];
}

- (void)captureNumber:(NSString *)moment completion:(void (^)(NSInteger))completion {
    [self captureNumber:moment digest:NO completion:^(NSInteger number, __unused NSData *digest) {
        if (completion) completion(number);
    }];
}

- (void)captureNumber:(NSString *)moment digest:(BOOL)wantDigest completion:(void (^)(NSInteger, NSData *))completion {
    UIViewController *controller = [self activePlayer];
    if ((!wantDigest && !self.testNumbers.selected && !self.boundaryTrace && !self.pictureMarkMode) || !controller) {
        if (completion) completion(-1, nil);
        return;
    }
    CFTimeInterval captured = CACurrentMediaTime();
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    NSString *context = nil;
    BOOL manual = self.boundaryTrace.manualComparison;
    YTPictureSamples *pictureSamples = self.boundaryTrace.pictureSamples;
    BOOL includeRenderClock = self.boundaryTrace.timeline || self.boundaryTrace.sampleHold || manual || pictureSamples ||
        [moment hasPrefix:@"rewind probe #"] || [moment hasPrefix:@"native seek probe #"] || [moment hasPrefix:@"step probe #"];
    CVPixelBufferRef picture = CopyTestPicture(self.playerView, includeRenderClock ? &context : NULL);
    if (context) [self note:[NSString stringWithFormat:@"picture source %@ captured=%.6f %@", moment, captured, context]];
    if (!picture) {
        [self note:[NSString stringWithFormat:@"readback %@ clock=%.7f picture unavailable", moment, clock]];
        if (completion) completion(-1, nil);
        return;
    }
    if (pictureSamples) {
        [self note:[NSString stringWithFormat:@"displayed picture attachments %@", PictureAttachmentSummary(picture)]];
        [self note:[pictureSamples describeNear:clock surface:PictureSurface(picture)]];
    }
    BOOL readNumber = !(manual || pictureSamples || wantDigest) || self.testNumbers.selected;
    if (!readNumber && !wantDigest) {
        CVPixelBufferRelease(picture);
        [self note:[NSString stringWithFormat:@"readback %@ captured=%.6f clock=%.7f picture available (OCR off)", moment, captured, clock]];
        if (completion) completion(-1, nil);
        return;
    }
    static dispatch_queue_t recognitionQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        recognitionQueue = dispatch_queue_create("YTTimeProbe.OCR", DISPATCH_QUEUE_SERIAL);
    });
    __weak typeof(self) weakSelf = self;
    dispatch_group_t group = self.pictureWork;
    dispatch_group_enter(group);
    dispatch_async(recognitionQueue, ^{
        NSString *number = readNumber ? ReadTestNumber(picture) : nil;
        NSString *method = nil;
        NSData *digest = wantDigest ? PictureDigest(picture, &method) : nil;
        OSType format = wantDigest ? CVPixelBufferGetPixelFormatType(picture) : 0;
        size_t width = wantDigest ? CVPixelBufferGetWidth(picture) : 0;
        size_t height = wantDigest ? CVPixelBufferGetHeight(picture) : 0;
        CVPixelBufferRelease(picture);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf note:[NSString stringWithFormat:@"readback %@ captured=%.6f clock=%.7f number=%@",
                moment, captured, clock, number ?: @"OCR-off"]];
            if (wantDigest) [weakSelf note:[NSString stringWithFormat:@"picture digest %@ available=%d format=0x%08x size=%zu×%zu method=%@",
                moment, digest != nil, (unsigned)format, width, height, method]];
            if (completion) {
                NSScanner *scanner = [NSScanner scannerWithString:number ?: @""];
                NSInteger value = -1;
                NSInteger limit = pictureSamples || wantDigest ? 10000 : weakSelf.pictureFPS == 60 ? 1200 : 600;
                BOOL valid = number.length == 4 && [scanner scanInteger:&value] && scanner.isAtEnd && value >= 0 && value < limit;
                completion(valid ? value : -1, digest);
            }
            dispatch_group_leave(group);
        });
    });
}

- (CGPoint)panelOrigin {
    return CGPointMake(self.center.x - CGRectGetWidth(self.bounds) / 2,
        self.center.y - CGRectGetHeight(self.bounds) / 2);
}

- (CGSize)panelDesignSize {
    return PanelPageSize(self.compactMode ? @"compact" : self.showingClipPage ? @"clips" : _mainFolded ? @"mainCollapsed" : @"main");
}

- (CGSize)panelSizeInSafeBounds:(CGRect)safe {
    CGSize design = [self panelDesignSize];
    CGFloat scale = MIN(1, MIN(CGRectGetWidth(safe) / design.width, CGRectGetHeight(safe) / design.height));
    if (scale <= 0) return CGSizeZero;
    return CGSizeMake(design.width * scale, design.height * scale);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize design = [self panelDesignSize];
    CGFloat scale = CGRectGetWidth(self.bounds) / design.width;
    CGRect designBounds = (CGRect){CGPointZero, design};
    self.surface.bounds = designBounds;
    self.surface.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    self.surface.transform = CGAffineTransformMakeScale(scale, scale);
    UIView *glass = self.glassHost.viewIfLoaded;
    glass.bounds = designBounds;
    glass.center = self.surface.center;
    glass.transform = self.surface.transform;
    self.edgeHost.viewIfLoaded.frame = self.bounds;
    self.edgeHost.viewIfLoaded.hidden = self.showingClipPage || !self.edgePanelPresented;
    glass.hidden = self.edgeBridge && !self.showingClipPage;
    self.contents.frame = (CGRect){CGPointZero, PanelPageSize(@"main")};
    self.compactContents.frame = (CGRect){CGPointZero, PanelPageSize(@"compact")};
    self.clipPage.frame = self.clipScroll.frame = (CGRect){CGPointZero, PanelPageSize(@"clips")};
    self.nativeClipHost.viewIfLoaded.frame = self.clipPage.bounds;
    NSDictionary *page = PanelPage(self.compactMode ? @"compact" : self.showingClipPage ? @"clips" : _mainFolded ? @"mainCollapsed" : @"main");
    CGFloat radius = [page[@"radius"] doubleValue];
    self.surface.backgroundColor = [HexColor(page[@"fill"]) colorWithAlphaComponent:[page[@"opacity"] doubleValue]];
    self.surface.layer.cornerRadius = radius;
    self.layer.shadowRadius = [page[@"shadow"] doubleValue] * scale;
    if (self.edgeBridge && !self.showingClipPage) {
        self.layer.shadowOpacity = 0;
        self.layer.shadowPath = nil;
    } else {
        self.layer.shadowOpacity = 0.26;
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius * scale].CGPath;
    }
}

- (void)fitAt:(CGPoint)origin {
    if (!self.window) return;
    if (self.edgeBridge && !self.showingClipPage) {
        CGRect viewport = DockingBounds(self.window);
        if (!CGRectEqualToRect(self.frame, viewport)) self.frame = viewport;
        return;
    }
    CGRect safe = self.edgeBridge ? DockingBounds(self.window) : SafeBounds(self.window);
    CGSize size = [self panelSizeInSafeBounds:safe];
    if (CGSizeEqualToSize(size, CGSizeZero)) return;
    CGPoint corner = CGPointMake(MAX(CGRectGetMinX(safe), MIN(origin.x, CGRectGetMaxX(safe) - size.width)),
                                 MAX(CGRectGetMinY(safe), MIN(origin.y, CGRectGetMaxY(safe) - size.height)));
    if (!CGSizeEqualToSize(size, self.bounds.size)) self.bounds = (CGRect){CGPointZero, size};
    CGPoint center = CGPointMake(corner.x + size.width / 2, corner.y + size.height / 2);
    if (!CGPointEqualToPoint(center, self.center)) self.center = center;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    if (self.edgeBridge && !self.showingClipPage) return NO;
    if ([gesture isKindOfClass:YTPanelTouchObserver.class]) return YES;
    if (!self.showingClipPage) return YES;
    CGPoint point = [touch locationInView:self.surface];
    CGFloat clipTop = CGRectGetMinY(LayerFrame(PanelItem(@"clips", @"片段卡片")));
    return point.y >= 0 && point.y < clipTop;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.edgeBridge && !self.showingClipPage) {
        if (self.hidden || self.alpha <= 0.01 || !self.userInteractionEnabled || !self.edgePanelPresented ||
            ![self.edgeBridge containsPoint:point viewport:self.bounds.size]) return nil;
        return [super hitTest:point withEvent:event] ?: self;
    }
    return [super hitTest:point withEvent:event];
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateBegan) {
        _foldFromBottom = NO;
        [self panelTouchActive:YES];
    }
    CGPoint shift = [pan translationInView:self.window];
    CGPoint origin = [self panelOrigin];
    [self fitAt:CGPointMake(origin.x + shift.x, origin.y + shift.y)];
    [pan setTranslation:CGPointZero inView:self.window];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled)
        [self finishWakeTouch];
}

- (UIViewController *)activePlayer {
    UIViewController *controller = self.controller;
    UIWindow *window = self.window ?: self.captureWindow;
    if (!window || self.playerView.window != window ||
        ![self.videoID isEqualToString:VideoID(controller)] || !ReadObject(controller, @"activeVideo") ||
        IsLive(controller)) return nil;
    for (UIView *view = self.playerView; view && view != window; view = view.superview) {
        if (view.hidden || view.alpha < 0.01) return nil;
    }
    return controller;
}

- (void)considerPlayer:(UIView *)player inWindow:(UIWindow *)window {
    if (_closing || !player || !window || player.window != window) return;
    UIWindow *priorWindow = self.window;
    if (!priorWindow || priorWindow.windowScene != window.windowScene) return;
    UIViewController *controller = PlayerController(player);
    id session = ReadObject(controller, @"activeVideo");
    if (!controller || !session || ![self.videoID isEqualToString:VideoID(controller)] ||
        IsLive(controller)) return;
    UIViewController *active = [self activePlayer];
    if (active && controller != active && session != self.playbackSession) return;

    if (priorWindow != window && objc_getAssociatedObject(window, &PanelKey)) return;
    BOOL changedBinding = controller != self.controller || player != self.playerView || priorWindow != window;
    if (changedBinding) {
        self.controller = controller;
        self.playerView = player;
        self.playbackSession = session;
        [self note:@"panel rebound to active player"];
        if (priorWindow != window) {
            UIViewController *panelController = objc_getAssociatedObject(priorWindow, &PanelControllerKey);
            objc_setAssociatedObject(window, &PanelControllerKey, panelController, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(priorWindow, &PanelControllerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (objc_getAssociatedObject(priorWindow, &PanelKey) == self) {
                objc_setAssociatedObject(priorWindow, &PanelKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            objc_setAssociatedObject(window, &PanelKey, self, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [window addSubview:self];
        }
    }
    self.hidden = PanelPlayerIsFloating(player, controller);
    CGSize windowSize = window.bounds.size;
    BOOL geometryChanged = !CGSizeEqualToSize(_lastWindowSize, windowSize);
    UIView *playerRoot = player;
    while (playerRoot.superview && playerRoot.superview != window) playerRoot = playerRoot.superview;
    NSUInteger playerIndex = [window.subviews indexOfObjectIdenticalTo:playerRoot];
    NSUInteger panelIndex = [window.subviews indexOfObjectIdenticalTo:self];
    BOOL playerAbovePanel = playerIndex != NSNotFound && panelIndex != NSNotFound && playerIndex > panelIndex;
    if (changedBinding || geometryChanged || playerAbovePanel) {
        UIViewController *presented = window.rootViewController.presentedViewController;
        while (presented.presentedViewController) presented = presented.presentedViewController;
        if (![presented isKindOfClass:UIAlertController.class] && ![presented isKindOfClass:UIActivityViewController.class]) {
            [window bringSubviewToFront:self];
        }
    }
    if (changedBinding || geometryChanged) {
        _lastWindowSize = windowSize;
        if (!_changingSize) [self fitAt:[self panelOrigin]];
    }
}

- (BOOL)checkPlaybackConnection {
    UIWindow *window = self.window;
    if (_closing || !window) return NO;
    if ([self.videoID isEqualToString:VideoID(self.controller)] && ReadObject(self.controller, @"activeVideo"))
        self.hidden = PanelPlayerIsFloating(self.playerView, self.controller);
    UIViewController *active = [self activePlayer];
    if (!active) {
        UIView *player = FindPanelPlayer(window, self.videoID, 0);
        if (player) [self considerPlayer:player inWindow:window];
        active = [self activePlayer];
    }
    if (active) {
        id session = ReadObject(active, @"activeVideo");
        self.playbackSession = session;
        uintptr_t identity = (uintptr_t)(__bridge const void *)session;
        if (identity && identity != _edgeSessionIdentity) {
            if (_edgeSessionIdentity) [self.edgeBridge resetDocking];
            _edgeSessionIdentity = identity;
        }
        _missingPlaybackSince = 0;
        if (!CGSizeEqualToSize(_lastWindowSize, window.bounds.size)) [self considerPlayer:self.playerView inWindow:window];
        return YES;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (!_missingPlaybackSince || self.controller.transitionCoordinator) _missingPlaybackSince = now;
    if (now - _missingPlaybackSince >= 0.8) {
        [self note:@"panel closed after playback detached"];
        [self close];
        return NO;
    }
    return YES;
}

- (double)periodWithFPS:(double)fps source:(NSString **)source {
    *source = @"当前格式";
    return isfinite(fps) && fps > 0 ? 1.0 / fps : NAN;
}

- (double)readSelectedFPSFor:(UIViewController *)controller {
    NSString *diagnosis;
    double fps = SelectedVideoFPS(controller, &diagnosis);
    if (![diagnosis isEqualToString:self.lastDiagnosis]) {
        self.lastDiagnosis = diagnosis;
        [self note:diagnosis];
    }
    return fps;
}

- (NSString *)pauseBasisFor:(UIViewController *)controller clock:(double)clock playing:(int)playing {
    BOOL still = ClockIsStill(clock, CACurrentMediaTime(), &_clockAnchor, &_clockStillSince);
    if (!controller) return nil;
    if (isfinite(_settledTarget)) {
        if (isfinite(clock) && fabs(clock - _settledTarget) < ArrivalTolerance && playing != 1)
            return @"paused-seek-settled";
        _settledTarget = NAN;
    }
    if (ReadFlag(controller, @"isPaused") == 1) return @"isPaused";
    if (ReadFlag(controller, @"isPlaybackPaused") == 1) return @"isPlaybackPaused";
    if (playing == 0) return @"isPlaying=false";
    return still ? @"clock-still" : nil;
}

- (void)disconnectBookmarkSamples {
    for (id receiver in self.bookmarkReceivers) {
        if (objc_getAssociatedObject(receiver, &BookmarkSamplesKey) == self.bookmarkSamples) {
            objc_setAssociatedObject(receiver, &BookmarkSamplesKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    self.bookmarkReceivers = nil;
    self.bookmarkSamples = nil;
    self.bookmarkVideo = nil;
}

- (void)updateBookmarkSamples:(UIViewController *)controller {
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    if (controller) FindReadbackLayers(self.playerView.layer, layers, 0);
    CALayer *layer = layers.count == 1 ? layers.firstObject : nil;
    id renderer = RendererEnqueueHook ? ReadObject(layer, @"sampleBufferRenderer") : nil;
    UIView *host = layer ? HostRenderView(self.playerView, layer) : nil;
    id sync = SynchronizerForReceiver(renderer) ?: SynchronizerForReceiver(layer);
    id video = ReadObject(controller, @"activeVideo");
    NSMutableArray *receivers = [NSMutableArray array];
    if (renderer && video) [receivers addObject:renderer];
    if (renderer && video && host) [receivers addObject:host];
    if (renderer && video && sync) [receivers addObject:sync];
    if (!receivers.count && !self.bookmarkReceivers.count) return;
    BOOL sameVideo = video && self.bookmarkVideo == video;
    if (sameVideo && [receivers isEqualToArray:self.bookmarkReceivers]) return;
    YTPictureSamples *prior = sameVideo && self.bookmarkSamples.renderer == renderer ? self.bookmarkSamples : nil;
    [self disconnectBookmarkSamples];
    if (!receivers.count) return;
    self.bookmarkSamples = prior ?: [YTPictureSamples new];
    self.bookmarkVideo = video;
    self.bookmarkSamples.renderer = renderer;
    self.bookmarkReceivers = receivers;
    for (id receiver in receivers) {
        objc_setAssociatedObject(receiver, &BookmarkSamplesKey, self.bookmarkSamples, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    YTBookmarkScope *scope = objc_getAssociatedObject(self.playerView, &ScopedBookmarkKey);
    @synchronized (scope) {
        if (ScopeIsCurrent(scope) && scope.video == video && scope.host == host && host &&
            (!scope.videoID.length || [scope.videoID isEqualToString:self.videoID])) {
            scope.confirmedPanelHistory = self.bookmarkSamples;
        }
    }
    [self note:[NSString stringWithFormat:@"bookmark samples observer attached renderer=%p sync=%p retainedPanelHistory=%d",
        renderer, sync, prior != nil]];
}

- (void)refresh {
    if (!_changingSize) [self fitAt:[self panelOrigin]];
    UIViewController *controller = [self activePlayer];
    if (!controller && self.boundaryTrace) [self finishBoundary:@"播放器已切换"];
    [self updateBookmarkSamples:controller];
    if (_rewindObserver && (!controller || [self rangeSynchronizer] != _rewindSynchronizer)) {
        [self cancelDirectRewind];
        [self stopLoop:@"direct rewind player or renderer changed"];
    }
    if (self.boundaryTrace.manualComparison && self.boundaryTrace.sampleHold &&
        ![self holdRendererIsCurrent:self.boundaryTrace.sampleHold]) {
        [self finishBoundary:@"渲染器已切换 · 对照终止"];
    }
    YTPictureSamples *samples = self.boundaryTrace.pictureSamples;
    if (samples) {
        NSMutableArray<CALayer *> *layers = [NSMutableArray array];
        FindReadbackLayers(self.playerView.layer, layers, 0);
        if (!samples.renderer || layers.count != 1 || ReadObject(layers.firstObject, @"sampleBufferRenderer") != samples.renderer) {
            [self finishBoundary:@"渲染器已切换 · 探查终止"];
        }
    }
    int playing = ReadFlag(controller, @"isPlaying");
    NSString *source;
    double fps = [self readSelectedFPSFor:controller];
    double period = [self periodWithFPS:fps source:&source];
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    NSString *pauseBasis = [self pauseBasisFor:controller clock:clock playing:playing];
    if (self.playingSavedClipID && _looping && !_rangeStarting && !self.seeking && pauseBasis &&
        CACurrentMediaTime() - _loopResumedAt >= 0.25 && ![self playbackIsRunning]) {
        [self stopLoop:@"saved clip paused"];
    }
    if (_stepAwaitingSettledClock && !self.seeking && !_serialStepToken) {
        if (!controller || playing == 1) {
            _stepAwaitingSettledClock = NO;
        } else if (pauseBasis && isfinite(clock) && isfinite(period) && !_serialStepWorkerBusy &&
                   CACurrentMediaTime() - _clockStillSince >= StepClockQuietTime) {
            _stepAwaitingSettledClock = NO;
            self.result.text = @"时间已稳定 · 可以继续步进";
            [self note:@"display step ready after paused clock settled"];
        }
    }
    BOOL canStep = controller && pauseBasis && playing != 1 && !self.seeking &&
        !_stepAwaitingSettledClock && !_serialStepWorkerBusy && isfinite(period) && isfinite(clock);
    SetPanelFPS(self.status,isfinite(period) ? [NSString stringWithFormat:@"%.2f fps", 1.0 / period] : @"—");
    self.transportButton.enabled = controller && !self.seeking &&
        (!self.boundaryTrace || self.boundaryTrace.timeline || self.boundaryTrace.manualComparison || self.boundaryTrace.pictureSamples) &&
        !self.markingPicture && !self.bookmarkJumpActive;
    self.back.enabled = self.forward.enabled = canStep &&
        !_looping && !self.boundaryTrace && !self.markingPicture && !self.bookmarkJumpActive;
    self.compactTransport.enabled = self.transportButton.enabled;
    self.compactBack.enabled = self.back.enabled;
    self.compactForward.enabled = self.forward.enabled;
    [self updateRangeWithClock:clock active:controller != nil paused:pauseBasis != nil];
    [self publishGlassPanel];
    if (self.comparisonBadge) self.range.text = self.comparisonBadge;
    NSString *gate = [NSString stringWithFormat:@"step gate enabled=%d player=%d isPlaying=%d pauseBasis=%@ clockValid=%d stepValid=%d seekPending=%d",
        canStep, controller != nil, playing, pauseBasis ?: @"-", isfinite(clock), isfinite(period), self.seeking];
    if (![gate isEqualToString:self.lastGate]) {
        self.lastGate = gate;
        [self note:gate];
    }
}

- (void)scheduleIdleAppearance {
    [_idleTimer invalidate];
    _idleTimer = nil;
    if (_keepVisible || (self.edgeBridge && !self.showingClipPage)) return;
    __weak typeof(self) weakSelf = self;
    _idleTimer = [NSTimer timerWithTimeInterval:7 repeats:NO block:^(__unused NSTimer *timer) {
        YTTimeStepPanel *panel = weakSelf;
        if (panel.window && !panel->_closing && !panel->_keepVisible &&
            (!panel.edgeBridge || panel.showingClipPage)) {
            panel.wakeShield.hidden = NO;
            [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut |
                UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                animations:^{ panel.alpha = 0.5; } completion:nil];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:_idleTimer forMode:NSRunLoopCommonModes];
}

- (void)panelTouchActive:(BOOL)active {
    if (_closing) return;
    [_idleTimer invalidate];
    if (active) {
        [self.layer removeAnimationForKey:@"opacity"];
        [UIView performWithoutAnimation:^{ self.alpha = 1; }];
    } else if (self.wakeShield.hidden) {
        [self scheduleIdleAppearance];
    } else {
        [self finishWakeTouch];
    }
}

- (void)finishWakeTouch {
    if (self.wakeShield.hidden) return;
    self.wakeShield.hidden = YES;
    [self panelTouchActive:YES];
    [self scheduleIdleAppearance];
}

- (void)observeTransportChangeFrom:(id)receiver playing:(BOOL)playing {
    if (_closing || !_initialTransportSampling || !self.window || !receiver) return;
    UIViewController *controller = [self activePlayer];
    if (controller && (receiver == controller || receiver == ReadObject(controller,@"activeVideo"))) {
        _transportEventTime = CACurrentMediaTime();
        _transportEventPlaying = playing;
    }
}

- (void)observeNativeTransportForPlayer:(UIViewController *)player state:(int)state {
    if (_closing || state < 0 || [self activePlayer] != player) return;
    if (_initialTransportSampling) {
        _initialNativeTransportState = state;
        return;
    }
    [self updateTransportIconForPlayback:state];
}
- (void)updateTransportIconForPlayback:(int)playing {
    if (playing < 0) return;
    BOOL running = playing == 1;
    NSString *label = running ? @"暂停" : @"播放";
    SetPanelButtonState(self.transportButton, running, label);
    SetPanelButtonState(self.compactTransport, running, label);
    for (UIButton *button in self.clipTransportActions) SetPanelButtonState(button, running, label);
    [self publishGlassPanel];
}

- (void)renderMarkSymbol:(NSString *)symbol transition:(NSString *)key active:(BOOL)active {
    YTPanelButton *button = (id)self.mark;
    NSDictionary *choice = button.symbolChoices[key];
    const EffectSpec *effect = EffectNamed(Text(choice[@"effect"],@"replace.magic"));
    if (!effect || UIAccessibilityIsReduceMotionEnabled() ||
        !ApplyPanelSymbolReplacement(button,symbol,active,effect,Text(choice[@"scope"],@"default"),Number(choice[@"speed"],1.4,0.1,4))) {
        [button setSymbolName:symbol active:active];
    }
}

- (void)showSavedBookmarkSymbol {
    YTPanelButton *button = (id)self.mark;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [button setSymbolName:@"bookmark.fill" active:NO];
        return;
    }
    // Unrelated glyphs fall back to Apple's scaling replacement. Keep both glyphs full size.
    [UIView transitionWithView:button.glyph duration:0.25 / 1.4
        options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionBeginFromCurrentState
        animations:^{ [button setSymbolName:@"bookmark.fill" active:NO]; } completion:nil];
}

- (void)setMarkProgressVisible:(BOOL)waiting {
    YTPanelButton *button = (id)self.mark;
    NSInteger stage = waiting ? 1 : [self hasRange] ? 2 : 0;
    if (stage == _displayedMarkStage) return;
    NSInteger previous = _displayedMarkStage;
    _displayedMarkStage = stage;
    NSUInteger generation = ++_markFeedbackGeneration;
    if ([button.glyph respondsToSelector:@selector(removeAllSymbolEffects)]) [button.glyph removeAllSymbolEffects];
    if (stage == 1) {
        [self renderMarkSymbol:@"exclamationmark.circle.fill" transition:@"markStart" active:YES];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,180*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel || panel->_markFeedbackGeneration != generation || UIAccessibilityIsReduceMotionEnabled()) return;
            UIImageView *glyph = ((YTPanelButton *)panel.mark).glyph;
            if ([glyph respondsToSelector:@selector(addSymbolEffect:options:animated:)]) {
                LoadSymbolFramework();
                id pulse = NativeEffect(EffectNamed(@"pulse"));
                if (pulse) [glyph addSymbolEffect:pulse options:NativeEffectPlaybackOptions(1,YES) animated:YES];
            }
        });
    } else if (stage == 2 && previous == 1) {
        [self renderMarkSymbol:@"checkmark.circle.fill" transition:@"markEnd" active:YES];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,700*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (panel && panel->_markFeedbackGeneration == generation) {
                [panel showSavedBookmarkSymbol];
                [panel publishGlassPanel];
            }
        });
    } else {
        [button setSymbolName:stage == 2 ? @"bookmark.fill" : button.stateSymbols.firstObject active:NO];
    }
}
- (void)toggleKeepVisible {
    _keepVisible = !_keepVisible;
    SetPanelButtonState(self.keepVisibleButton, _keepVisible, @"持续显示");
    self.keepVisibleButton.accessibilityValue = _keepVisible ? @"开" : @"关";
    [self panelTouchActive:YES];
    [self publishEdgePanel];
    [self scheduleIdleAppearance];
}

#include "PanelActions.inc"
- (void)applyMainFoldLayoutKeepingExtras:(BOOL)keepExtras {
    NSString *page = _mainFolded ? @"mainCollapsed" : @"main";
    for (UIView *view in self.contents.subviews) {
        NSString *role = objc_getAssociatedObject(view,&MainLayoutRoleKey);
        if (!role) continue;
        NSDictionary *item = PanelItem(page,role);
        view.hidden = !item && !keepExtras;
        if (!item) continue;
        view.frame = LayerFrame(item);
        if ([role isEqualToString:@"展开／收起主面板"]) {
            YTPanelButton *button = (id)view;
            button.verticalAlignment = Text(item[@"verticalAlign"],@"center");
            [button setSymbolName:item[@"symbol"]];
            button.accessibilityLabel = _mainFolded ? @"展开主面板" : @"收起主面板";
        }
    }
    SetPanelFPS(self.status,self.status.text ?: @"—");
}

- (void)toggleMainFold {
    if (_closing || _changingSize || self.compactMode || self.showingClipPage || !self.window) return;
    CGPoint origin = [self panelOrigin];
    CGFloat oldBottom = origin.y + CGRectGetHeight(self.bounds);
    _mainFolded = !_mainFolded;
    _changingSize = YES;
    BOOL collapsing = _mainFolded;
    CGRect safe = SafeBounds(self.window);
    CGFloat targetHeight = [self panelSizeInSafeBounds:safe].height;
    if (!collapsing) _foldFromBottom = origin.y + targetHeight > CGRectGetMaxY(safe);
    if (_foldFromBottom) origin.y = oldBottom - targetHeight;
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();

    NSMutableArray<UIImageView *> *extraGlyphs = [NSMutableArray array];
    if (!reduce && !self.glassHost) {
        for (UIView *view in self.contents.subviews) {
            NSString *role = objc_getAssociatedObject(view, &MainLayoutRoleKey);
            if (![view isKindOfClass:YTPanelButton.class] || !role || PanelItem(@"mainCollapsed", role)) continue;
            UIImageView *glyph = ((YTPanelButton *)view).glyph;
            [extraGlyphs addObject:glyph];
            if (collapsing) RunPanelIconEffect(glyph, @{@"effect":@"disappear", @"scope":@"default", @"speed":@1});
            else glyph.hidden = YES;
        }
    }
    [self layoutIfNeeded];
    [UIView animateWithDuration:reduce ? 0 : 0.20 delay:0 options:UIViewAnimationOptionCurveEaseInOut
        animations:^{
            [self applyMainFoldLayoutKeepingExtras:collapsing && !reduce && !self.glassHost];
            [self fitAt:origin];
            [self setNeedsLayout];
            [self publishGlassPanel];
            [self layoutIfNeeded];
        } completion:^(__unused BOOL finished) {
            [self applyMainFoldLayoutKeepingExtras:NO];
            self->_changingSize = NO;
        }];
    if (!collapsing && extraGlyphs.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (self->_closing || self->_mainFolded) return;
            LoadSymbolFramework();
            id disappear = NativeEffect(EffectNamed(@"disappear"));
            id appear = NativeEffect(EffectNamed(@"appear"));
            for (UIImageView *glyph in extraGlyphs) {
                if (disappear && appear && [glyph respondsToSelector:@selector(addSymbolEffect:options:animated:)]) {
                    [glyph removeAllSymbolEffects];
                    [glyph addSymbolEffect:disappear options:NativeEffectOptions(1) animated:NO];
                    glyph.hidden = NO;
                    [glyph addSymbolEffect:appear options:NativeEffectOptions(1) animated:YES];
                } else glyph.hidden = NO;
            }
        });
    }
}
- (void)showPanelModeCompact:(BOOL)compact clips:(BOOL)clips {
    if (_closing || _changingSize || !self.window || (self.compactMode == compact && self.showingClipPage == clips)) return;
    _changingSize = YES;
    [_idleTimer invalidate];
    CGPoint midpoint = self.center;
    BOOL shouldScale = !self.glassHost && !self.edgeHost && !UIAccessibilityIsReduceMotionEnabled();
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            self.alpha = 0;
            if (shouldScale) self.transform = CGAffineTransformMakeScale(0.94,0.94);
        } completion:^(BOOL finished) {
            if (self->_closing || !self.window) { self->_changingSize = NO; return; }
            self.transform = CGAffineTransformIdentity;
            self.compactMode = compact;
            self.showingClipPage = clips;
            self.wakeShield.hidden = YES;
            if (!clips && self.clipQuery.length) { self.clipQuery = nil; self.shownClips = nil; }
            self.contents.hidden = compact || clips;
            self.compactContents.hidden = !compact;
            self.clipPage.hidden = !clips;
            CGRect safe = self.edgeBridge ? DockingBounds(self.window) : SafeBounds(self.window);
            CGSize size = [self panelSizeInSafeBounds:safe];
            CGPoint origin = clips ? CGPointMake(CGRectGetMaxX(safe)-size.width, CGRectGetMidY(safe)-size.height/2) :
                CGPointMake(midpoint.x-size.width/2, midpoint.y-size.height/2);
            [self fitAt:origin];
            if (clips) [self updateClipPage];
            [self refresh];
            [self setNeedsLayout];
            [self layoutIfNeeded];
            if (!clips && self.edgePanelPresented) [self.edgeBridge reveal];
            if (shouldScale) self.transform = CGAffineTransformMakeScale(0.94,0.94);
            [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut
                animations:^{ self.alpha = 1; self.transform = CGAffineTransformIdentity; }
                completion:^(BOOL completed) {
                    self->_changingSize = NO;
                    [self scheduleIdleAppearance];
                }];
        }];
}

- (void)toggleCompactPanel {
    [self showPanelModeCompact:!self.compactMode clips:NO];
}

- (void)openCompactFromClips {
    [self showPanelModeCompact:YES clips:NO];
}

- (int)nativeTransportState:(UIViewController *)player {
    return FrameStepTransportState(player);
}
- (void)primeInitialTransportIcon {
    UIViewController *player = [self activePlayer];
    if (!player) { [self updateTransportIconForPlayback:0]; return; }
    UIControl *native = NativeControlForPlayer(player);
    int authoritative = [self nativeTransportState:player];
    NativeProbeAdd([NSString stringWithFormat:@"panel initial control=%@ state=%d",
        native ? NSStringFromClass(native.class) : @"unresolved", authoritative]);
    if (authoritative >= 0) {
        YTNativeTransportProbe *probe = objc_getAssociatedObject(native, &NativeTransportProbeKey);
        probe.lastEventState = authoritative;
        for (YTPanelButton *button in @[(id)self.transportButton,(id)self.compactTransport]) {
            if (button.stateSymbols.count < 2) continue;
            const BOOL playing = authoritative == 1;
            [button setSymbolName:button.stateSymbols[authoritative] active:playing];
            button.accessibilityLabel = playing ? @"暂停" : @"播放";
        }
        _transportEventTime = CACurrentMediaTime();
        _transportEventPlaying = authoritative == 1;
        return;
    }
    double first = ReadTime(player,@"currentVideoMediaTime");
    CFTimeInterval eventAtStart = _transportEventTime;
    YTPanelButton *control = (id)self.transportButton;
    _initialNativeTransportState = -1;
    _initialTransportSampling = YES;
    control.glyph.hidden = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel->_closing) return;
        UIViewController *current = [panel activePlayer];
        double second = ReadTime(current,@"currentVideoMediaTime");
        int reported = ReadFlag(current,@"isPlaying");
        BOOL explicitPause = ReadFlag(current,@"isPaused") == 1 || ReadFlag(current,@"isPlaybackPaused") == 1;
        int state = reported == 1 ? 1 : 0;
        if (current == player && isfinite(first) && isfinite(second)) state = fabs(second-first) >= 0.015 ? 1 : 0;
        if (explicitPause) state = 0;
        if (panel->_transportEventTime > eventAtStart) state = panel->_transportEventPlaying ? 1 : 0;
        int nativeState = panel->_initialNativeTransportState;
        if (nativeState >= 0) state = nativeState;
        panel->_transportEventPlaying = state == 1;
        panel->_transportEventTime = CACurrentMediaTime();
        panel->_initialTransportSampling = NO;
        [panel updateTransportIconForPlayback:state];
        control.glyph.hidden = NO;
    });
}
#include "GlassPanelBridge.inc"
#include "EdgePanelBridge.inc"

- (void)startNear:(CGRect)launcherFrame {
    self.alpha = self.edgeBridge ? 1 : 0;
    CGPoint origin = CGPointMake(CGRectGetMinX(launcherFrame), CGRectGetMaxY(launcherFrame) + 6);
    NSString *savedOrigin = [NSUserDefaults.standardUserDefaults stringForKey:PanelOriginKey];
    if (savedOrigin.length) {
        CGPoint saved = CGPointFromString(savedOrigin);
        if (isfinite(saved.x) && isfinite(saved.y)) origin = saved;
    }
    _lastWindowSize = self.window.bounds.size;
    _mainFolded = YES;
    [self applyMainFoldLayoutKeepingExtras:NO];
    [self updateClipPage];
    [self fitAt:origin];
    [self primeInitialTransportIcon];
    [self note:[NSString stringWithFormat:@"panel opened · bookmark lifecycle hooks=%@", [RenderHooks componentsJoinedByString:@", "]]];
    [self refresh];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.edgeBridge) {
        __weak typeof(self) openingPanel = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = openingPanel;
            if (panel.window && !panel->_closing && panel.edgePanelPresented && !panel.showingClipPage)
                [panel.edgeBridge reveal];
        });
    } else {
        if (!self.glassHost && !UIAccessibilityIsReduceMotionEnabled()) self.transform = CGAffineTransformMakeScale(0.94, 0.94);
        [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
            animations:^{ self.alpha = 1; self.transform = CGAffineTransformIdentity; } completion:nil];
    }
    [self scheduleIdleAppearance];
    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        YTTimeStepPanel *panel = weakSelf;
        if ([panel checkPlaybackConnection]) {
            [panel refresh];
            if (panel->_rangeBoundaryObserver) [panel checkLoop];
        } else {
            [timer invalidate];
        }
    }];
}

- (void)transport:(NSString *)name {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking) return;
    SEL selector = NSSelectorFromString(name);
    if (!TypedMethod(controller, selector, 2, 'v', 0)) {
        self.result.text = @"请使用 YouTube 的播放／暂停键";
        [self note:[name stringByAppendingString:@" unavailable"]];
        return;
    }
    [self note:[NSString stringWithFormat:@"%@ request clock=%.7f", name, ReadTime(controller, @"currentVideoMediaTime")]];
    if (selector == @selector(play)) {
        [self clearMarkUndo];
        _clockAnchor = _settledTarget = NAN;
        _stepAwaitingSettledClock = NO;
    }
    RunTimelineCall(self.boundaryTrace, name, YES, ^{
        ((void (*)(id, SEL))objc_msgSend)(controller, selector);
    });
    [self refresh];
}
- (void)toggleTransport {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking) return;
    int playing = [self nativeTransportState:controller];
    if (playing < 0) playing = ((YTPanelButton *)self.transportButton).showingActive ? 1 : 0;
    if (playing == 1) [self pauseVideo];
    else [self playVideo];
    NativeProbeAdd(playing == 1 ? @"panel transport requested pause" : @"panel transport requested play");
}

- (void)pauseVideo {
    [self cancelDirectRewind];
    [self stopLoop:@"panel pause"];
    [self transport:@"pause"];
}

- (void)playVideo {
    [self cancelDirectRewind];
    [self stopLoop:@"panel play"];
    [self transport:@"play"];
}
- (void)stepBack { [self step:-1]; }
- (void)stepForward { [self step:1]; }

- (double)pausedPicturePTSFor:(UIViewController *)controller duration:(double *)durationOut
                  renderClock:(double *)renderClockOut source:(NSString **)sourceOut diagnostics:(BOOL)diagnostics {
    [self updateBookmarkSamples:controller];
    YTPictureSamples *samples = self.bookmarkSamples;
    YTBookmarkScope *scope = objc_getAssociatedObject(self.playerView, &ScopedBookmarkKey);
    id video = ReadObject(controller, @"activeVideo");
    AVSampleBufferRenderSynchronizer *sync = SynchronizerForReceiver(samples.renderer);
    if (!sync && samples.renderer && scope.renderer == samples.renderer && ScopeIsCurrent(scope)) sync = scope.sync;
    if (!sync) {
        for (id receiver in self.bookmarkReceivers) {
            if ([receiver isKindOfClass:AVSampleBufferRenderSynchronizer.class]) sync = receiver;
        }
    }
    CMTimebaseRef timebase = sync.timebase;
    CMTime renderClock = timebase ? CMTimebaseGetTime(timebase) : kCMTimeInvalid;
    double rate = timebase ? CMTimebaseGetEffectiveRate(timebase) : NAN;
    CMTime sampleDuration = kCMTimeInvalid, earlyDuration = kCMTimeInvalid;
    NSString *source = @"clock-not-paused", *earlySource = @"not-collecting";
    CMTime panelPTS = kCMTimeInvalid, earlyPTS = kCMTimeInvalid;
    NSString *scopeStatus = nil;
    @synchronized (scope) {
        BOOL sameVideo = ScopeIsCurrent(scope) && scope.video == video &&
            (!scope.videoID.length || !self.videoID.length || [scope.videoID isEqualToString:self.videoID]);
        BOOL bound = sameVideo && samples.renderer && scope.renderer == samples.renderer &&
            !scope.awaitingSource && (!scope.sync || scope.sync == sync);
        if (rate == 0) {
            if (!video || self.bookmarkVideo != video || (scope && !sameVideo)) source = @"playback-source-unconfirmed";
            else if (samples) panelPTS = [samples candidateAt:renderClock duration:&sampleDuration source:&source];
            if (bound) earlyPTS = [scope.history candidateAt:renderClock duration:&earlyDuration source:&earlySource];
        }
        if (diagnostics) scopeStatus = [NSString stringWithFormat:@"bound=%d %@", bound, [scope diagnosis] ?: @"no-activation"];
        if (diagnostics && bound) [self note:[NSString stringWithFormat:@"bookmark scoped history\n%@", [scope.history describeNear:CMTimeGetSeconds(renderClock) surface:0]]];
    }
    BOOL useEarly = CMTIME_IS_NUMERIC(earlyPTS);
    double seconds = CMTimeGetSeconds(useEarly ? earlyPTS : panelPTS);
    double frameDuration = CMTimeGetSeconds(useEarly ? earlyDuration : sampleDuration);
    double renderSeconds = CMTimeGetSeconds(renderClock);
    if (diagnostics) [self note:[NSString stringWithFormat:@"bookmark coverage clock=%.9f panelPTS=%.9f scopedPTS=%.9f panelSource=%@ scopedSource=%@ selected=%@ %@",
        renderSeconds, CMTimeGetSeconds(panelPTS), CMTimeGetSeconds(earlyPTS),
        source, earlySource, useEarly ? @"scoped" : CMTIME_IS_NUMERIC(panelPTS) ? @"panel" : @"progress", scopeStatus]];
    if (useEarly) source = earlySource;
    if (diagnostics && samples) [self note:[NSString stringWithFormat:@"bookmark panel history\n%@", [samples describeNear:renderSeconds surface:0]]];
    double duration = ReadTime(controller, @"currentVideoTotalMediaTime");
    if (!isfinite(seconds) || seconds < 0 || (isfinite(duration) && seconds > duration)) seconds = NAN;

    if (durationOut) *durationOut = frameDuration;
    if (renderClockOut) *renderClockOut = renderSeconds;
    if (sourceOut) *sourceOut = source;
    return seconds;
}

- (void)finishSerialStep:(NSString *)reason confirmed:(BOOL)confirmed {
    if (!_serialStepToken) return;
    NSUInteger token = _serialStepToken;
    CFTimeInterval elapsed = (CACurrentMediaTime() - _serialStepStarted) * 1000;
    _serialStepToken = 0;
    _serialStepBaseline = _serialStepCandidate = nil;
    _serialStepRenderer = nil;
    [_serialStepLink invalidate];
    _serialStepLink = nil;
    dispatch_group_leave(self.pictureWork);
    BOOL currentSeek = token == self.seekToken;
    UIViewController *controller = currentSeek ? [self activePlayer] : nil;
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    confirmed = confirmed && controller && ReadFlag(controller, @"isPlaying") != 1 &&
        isfinite(clock) && fabs(clock - _serialStepTarget) < _serialStepTolerance;
    [self note:[NSString stringWithFormat:@"display step #%lu finish reason=%@ confirmed=%d elapsedMs=%.2f",
        (unsigned long)token, reason, confirmed, elapsed]];
    if (!currentSeek) return;
    self.seeking = NO;
    _stepAwaitingSettledClock = !confirmed && controller && ReadFlag(controller, @"isPlaying") != 1;
    _settledTarget = confirmed ? clock : NAN;
    if (!confirmed) _clockAnchor = NAN;
    self.result.text = confirmed ? @"检测到画面更新" : _stepAwaitingSettledClock ?
        @"等待画面稳定" : @"步进等待已结束";
    [self refresh];
}

- (void)readSerialStepPicture:(CADisplayLink *)link {
    NSUInteger token = _serialStepToken;
    if (!_serialStepNeedsBaseline && (!link || link != _serialStepLink)) return;
    UIViewController *controller = [self activePlayer];
    if (!token) return;
    if (!controller || self.seekToken != token || ReadFlag(controller, @"isPlaying") == 1) {
        [self finishSerialStep:@"playback-changed" confirmed:NO];
        return;
    }
    if (!self.bookmarkSamples.renderer || self.bookmarkSamples.renderer != _serialStepRenderer) {
        [self finishSerialStep:@"renderer-changed" confirmed:NO];
        return;
    }
    if (_serialStepWorkerBusy) return;
    BOOL baseline = _serialStepNeedsBaseline;
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    if (!baseline && (!isfinite(clock) || fabs(clock - _serialStepTarget) >= _serialStepTolerance)) {
        _serialStepCandidate = nil;
        return;
    }
    CVPixelBufferRef picture = CopyTestPicture(self.playerView, NULL);
    if (!picture) {
        if (baseline) [self finishSerialStep:@"no-baseline-picture" confirmed:NO];
        return;
    }
    _serialStepNeedsBaseline = NO;
    _serialStepWorkerBusy = YES;
    CFTimeInterval captured = CACurrentMediaTime();
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("YTTimeProbe.StepReadback", DISPATCH_QUEUE_SERIAL); });
    __weak typeof(self) weakSelf = self;
    dispatch_async(queue, ^{
        @autoreleasepool {
            NSData *signature = StepPictureSignature(picture);
            CVPixelBufferRelease(picture);
            dispatch_async(dispatch_get_main_queue(), ^{
                YTTimeStepPanel *panel = weakSelf;
                if (!panel) return;
                panel->_serialStepWorkerBusy = NO;
                if (panel->_serialStepToken != token) return;
                if (baseline) {
                    panel->_serialStepBaseline = signature;
                    if (!signature) [panel finishSerialStep:@"baseline-unreadable" confirmed:NO];
                    return;
                }
                if (!ComparablePictureDigests(panel->_serialStepBaseline, signature)) {
                    [panel finishSerialStep:@"picture-format-changed-or-unavailable" confirmed:NO];
                    return;
                }
                if ([panel->_serialStepBaseline isEqualToData:signature]) {
                    panel->_serialStepCandidate = nil;
                    return;
                }
                if ([panel->_serialStepCandidate isEqualToData:signature]) {
                    [panel note:[NSString stringWithFormat:@"display step #%lu picture changed capturedAt=%.6f clock=%.9f",
                        (unsigned long)token, captured, clock]];
                    [panel finishSerialStep:@"stable-picture-change" confirmed:YES];
                } else {
                    panel->_serialStepCandidate = signature;
                }
            });
        }
    });
}

- (BOOL)beginSerialStep:(NSUInteger)token target:(double)target tolerance:(double)tolerance {
    _serialStepTarget = target;
    _serialStepTolerance = tolerance;
    if (!self.bookmarkSamples.renderer || _serialStepWorkerBusy) return NO;
    _serialStepToken = token;
    _serialStepRenderer = self.bookmarkSamples.renderer;
    _serialStepStarted = CACurrentMediaTime();
    _serialStepNeedsBaseline = YES;
    dispatch_group_enter(self.pictureWork);
    [self readSerialStepPicture:nil];
    if (!_serialStepToken) return NO;
    _serialStepLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(readSerialStepPicture:)];
    [_serialStepLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 650 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (panel && panel->_serialStepToken == token) [panel finishSerialStep:@"timeout" confirmed:NO];
    });
    [self note:[NSString stringWithFormat:@"display step #%lu armed target=%.9f", (unsigned long)token, target]];
    return YES;
}

- (void)step:(NSInteger)direction {
    [self step:direction minimum:-INFINITY maximum:INFINITY];
}

- (void)step:(NSInteger)direction minimum:(double)minimum maximum:(double)maximum {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.boundaryTrace || self.seeking || _stepAwaitingSettledClock || _serialStepWorkerBusy) return;
    NSString *source;
    double period = [self periodWithFPS:[self readSelectedFPSFor:controller] source:&source];
    double before = ReadTime(controller, @"currentVideoMediaTime");
    if (!isfinite(period) || !isfinite(before)) return;
    NSString *pauseBasis = [self pauseBasisFor:controller clock:before playing:ReadFlag(controller, @"isPlaying")];
    if (!pauseBasis) {
        self.result.text = @"请先暂停视频";
        [self refresh];
        return;
    }
    if (_looping) return;
    double stepDuration = period;
    [self note:[NSString stringWithFormat:@"step input direction=%+ld fps=%.6f", (long)direction, 1.0 / period]];
    double anchor = before;
    NSString *anchorKind = @"progress";
    if (![pauseBasis isEqualToString:@"paused-seek-settled"]) {
        double sampleDuration, renderClock;
        NSString *candidateSource;
        double picturePTS = [self pausedPicturePTSFor:controller duration:&sampleDuration
            renderClock:&renderClock source:&candidateSource diagnostics:NO];
        // A format switch can leave old samples in the render history.
        BOOL durationMatches = isfinite(sampleDuration) && fabs(sampleDuration - period) <= period * 0.05;
        if (isfinite(picturePTS) && durationMatches && fabs(picturePTS - before) <= period + ArrivalTolerance) {
            anchor = picturePTS;
            anchorKind = @"picture-pts";
        }
        [self note:[NSString stringWithFormat:@"step origin progress=%.9f render=%.9f observedPTS=%.9f duration=%.9f source=%@ selected=%@",
            before, renderClock, picturePTS, sampleDuration, candidateSource, anchorKind]];
    }
    double nominal = MAX(minimum, MIN(maximum, anchor + direction * stepDuration));
    NSString *label = [NSString stringWithFormat:@"step direction=%+ld basis=%@ fps=%.6f multiplier=1 stepMs=%.6f origin=%@ anchor=%.9f nominal=%.9f",
        (long)direction, source, 1.0 / period, stepDuration * 1000, anchorKind, anchor, nominal];
    [self seek:nominal label:label forcePause:[pauseBasis isEqualToString:@"clock-still"] completion:nil];
}

- (void)seek:(double)target label:(NSString *)label forcePause:(BOOL)forcePause completion:(void (^)(BOOL))completion {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking || !isfinite(target)) {
        if (completion) completion(NO);
        return;
    }
    double before = ReadTime(controller, @"currentVideoMediaTime");
    double duration = ReadTime(controller, @"currentVideoTotalMediaTime");
    target = MAX(0, target);
    if (isfinite(duration) && duration > 0) target = MIN(duration, target);
    SEL selector = NSSelectorFromString(@"seekToTime:");
    BOOL doubleSeek = TypedMethod(controller, selector, 3, 'v', 'd') != NULL;
    BOOL floatSeek = !doubleSeek && TypedMethod(controller, selector, 3, 'v', 'f') != NULL;
    SEL pause = @selector(pause);
    if ((!doubleSeek && !floatSeek) || (forcePause && !TypedMethod(controller, pause, 2, 'v', 0))) {
        self.result.text = @"播放器的暂停或跳转接口不可用";
        [self note:[label stringByAppendingString:@" unavailable"]];
        if (completion) completion(NO);
        return;
    }
    BOOL timeline = self.boundaryTrace.timeline;
    BOOL stepProbe = !timeline && !self.boundaryTrace && self.testNumbers.selected &&
        self.bookmarkSamples.renderer && ([label hasPrefix:@"step "] || [label isEqualToString:@"jump start"] ||
            [label hasPrefix:@"picture jump start "]);
    BOOL captureSeek = !stepProbe && !timeline && !_looping && !self.boundaryTrace.pictureSamples && !self.bookmarkJumpActive &&
        (self.testNumbers.selected || self.boundaryTrace || self.pictureMarkMode);
    if (captureSeek) [self captureNumber:[NSString stringWithFormat:@"seek #%lu before %@", (unsigned long)self.seekToken + 1, label]];
    BOOL manual = self.boundaryTrace.manualComparison;
    if (stepProbe && fabs(target - before) >= 0.000001) {
        NSString *phase = [NSString stringWithFormat:@"step probe #%lu", (unsigned long)self.seekToken + 1];
        [self startSeekProbeForPhase:phase requestTime:CACurrentMediaTime() targetPTS:target nativeSeek:YES];
        if (!_lightRewindSampling) [self attachStepAuditFor:controller origin:before target:target];
        [_rewindProbe seekSentAt:CACurrentMediaTime()];
    }
    if (forcePause && !timeline) {
        if (stepProbe) [_rewindProbe recordEvent:@"internal pause enter"];
        ((void (*)(id, SEL))objc_msgSend)(controller, pause);
        if (stepProbe) [_rewindProbe recordEvent:@"internal pause return"];
    }
    _settledTarget = NAN;
    if (isfinite(before) && fabs(target - before) < 0.000001) {
        if (forcePause && timeline) RunTimelineCall(self.boundaryTrace, @"seek no-op / pause", YES, ^{
            ((void (*)(id, SEL))objc_msgSend)(controller, pause);
        });
        _settledTarget = before;
        if (completion) completion(YES);
        [self refresh];
        return;
    }
    [self clearMarkUndo];
    BOOL pausedNavigation = [label hasPrefix:@"step "] || [label isEqualToString:@"jump start"] ||
        [label hasPrefix:@"picture jump start "];
    self.seeking = YES;
    NSUInteger token = ++self.seekToken;
    double tolerance = isfinite(before) ? MAX(0.000002, MIN(ArrivalTolerance, fabs(target - before) / 4)) : ArrivalTolerance;
    CFTimeInterval requested = CACurrentMediaTime();
    self.result.text = [NSString stringWithFormat:@"%.6f → %.6f s", before, target];
    [self note:[NSString stringWithFormat:@"seek #%lu %@ start=%.7f target=%.7f", (unsigned long)token, label, before, target]];
    if (!timeline && !manual) [self.boundaryTrace begin:[NSString stringWithFormat:@"seek #%lu %@", (unsigned long)token, label] label:label];
    if (manual) [self.boundaryTrace recordEvent:[NSString stringWithFormat:@"dispatch seek #%lu target=%.9f", (unsigned long)token, target]];
    if ([label isEqualToString:FlashStartLabel]) [self.boundaryTrace.sampleHold arm];
    BOOL singleStep = [label hasPrefix:@"step "];
    BOOL waitingForPicture = singleStep && [self beginSerialStep:token target:target tolerance:tolerance];
    if (singleStep && !waitingForPicture) {
        [self note:[NSString stringWithFormat:@"display step #%lu readback unavailable; wait for paused clock", (unsigned long)token]];
        _stepAwaitingSettledClock = YES;
        _clockAnchor = NAN;
        self.seeking = YES;
    }
    double requestedTarget = target;
    RunTimelineCall(self.boundaryTrace, [NSString stringWithFormat:@"seek #%lu %@ target=%.9f", (unsigned long)token, label, target], YES, ^{
        if (forcePause && timeline) ((void (*)(id, SEL))objc_msgSend)(controller, pause);
        uintptr_t previous = ManualSeekController;
        BOOL priorPluginSeek = PluginSeekInFlight;
        PluginSeekInFlight = YES;
        if (self.boundaryTrace.manualComparison) ManualSeekController = (uintptr_t)(__bridge void *)controller;
        if (pausedNavigation) [self note:[NSString stringWithFormat:@"seek #%lu dispatch target=%.9f", (unsigned long)token, requestedTarget]];
        if (stepProbe) [_rewindProbe recordEvent:[NSString stringWithFormat:@"seek dispatch target=%.9f", requestedTarget]];
        if (doubleSeek) ((void (*)(id, SEL, double))objc_msgSend)(controller, selector, requestedTarget);
        else ((void (*)(id, SEL, float))objc_msgSend)(controller, selector, (float)requestedTarget);
        if (stepProbe) [_rewindProbe recordEvent:@"seek returned"];
        ManualSeekController = previous;
        PluginSeekInFlight = priorPluginSeek;
    });
    [self refresh];
    __weak typeof(self) weakSelf = self;
    if (captureSeek) {
        dispatch_group_t group = self.pictureWork;
        for (NSNumber *delay in @[@16, @40, @100, @320]) {
            dispatch_group_enter(group);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                YTTimeStepPanel *panel = weakSelf;
                if (panel.seekToken == token) {
                    [panel captureNumber:[NSString stringWithFormat:@"seek #%lu +%@ms %@", (unsigned long)token, delay, label]];
                }
                dispatch_group_leave(group);
            });
        }
    }
    if (waitingForPicture) return;
    for (NSNumber *delay in @[@35, @70, @105, @160, @250, @420]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel.window || token != panel.seekToken || !panel.seeking) return;
            UIViewController *current = [panel activePlayer];
            double clock = ReadTime(current, @"currentVideoMediaTime");
            BOOL arrived = current && isfinite(clock) && fabs(clock - target) < tolerance;
            if (!arrived && current && delay.intValue != 420) return;
            panel.seeking = NO;
            panel->_settledTarget = arrived ? clock : NAN;
            if (!arrived) {
                panel->_clockAnchor = NAN;
            }
            [panel note:[NSString stringWithFormat:@"seek #%lu %@ after=%.1fms target=%.7f clock=%.7f arrived=%d",
                (unsigned long)token, label, (CACurrentMediaTime() - requested) * 1000, target, clock, arrived]];
            if (singleStep && panel->_stepAwaitingSettledClock) {
                panel->_clockAnchor = NAN;
                panel.result.text = @"等待画面稳定";
            } else {
                panel.result.text = [NSString stringWithFormat:@"目标 %.6f s · 回读 %.6f s\n%@", target, clock,
                    arrived ? @"请对照实际画面" : @"未确认抵达目标"];
            }
            if (completion) completion(arrived);
            [panel refresh];
        });
    }
}

- (BOOL)hasRange { return isfinite(_firstMark) && isfinite(_lastMark) && _lastMark > _firstMark; }

- (BOOL)hasPictureRange {
    return self.pictureMarkMode && self.pictureFPS > 0 && [self hasRange] && _firstNumber >= 0 && _lastNumber > _firstNumber;
}

- (BOOL)usesPicturePosition { return [self hasPictureRange] && !self.pictureUsesRecordedTime; }
- (void)resetBookmarkMetadata {
    _firstBookmarkPTS = _lastBookmarkPTS = _firstBookmarkDuration = _lastBookmarkDuration = NAN;
    _firstBookmarkImage = _lastBookmarkImage = _firstClipCover = nil;
    _firstBookmarkNumber = _lastBookmarkNumber = -1;
}

- (BOOL)usesBookmarkPTS:(BOOL)start {
    if (self.pictureMarkMode) return NO;
    double first = isfinite(_firstBookmarkPTS) ? _firstBookmarkPTS : _firstMark;
    double last = isfinite(_lastBookmarkPTS) ? _lastBookmarkPTS : _lastMark;
    if ([self hasRange] && first >= last) return NO;
    double pts = start ? _firstBookmarkPTS : _lastBookmarkPTS;
    return isfinite(pts) && pts >= 0;
}

- (double)replayStart {
    if ([self usesPicturePosition]) return _firstNumber / self.pictureFPS;
    return [self usesBookmarkPTS:YES] ? _firstBookmarkPTS : _firstMark;
}

- (double)replayEnd {
    if ([self usesPicturePosition]) return _lastNumber / self.pictureFPS;
    return [self usesBookmarkPTS:NO] ? _lastBookmarkPTS : _lastMark;
}

- (void)toggleOrigin {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking || _looping || self.markingPicture || self.bookmarkJumpActive ||
        self.boundaryTrace || isfinite(_firstMark)) return;
    if (isfinite(_originClock)) {
        _originClock = _originPTS = _originFrameDuration = NAN;
        _edgeOriginCover = nil;
        [self note:@"origin cleared"];
        [self refresh];
        return;
    }
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    if (!isfinite(clock) || ![self pauseBasisFor:controller clock:clock playing:ReadFlag(controller, @"isPlaying")]) return;
    double frameDuration, renderClock;
    NSString *source;
    double pts = [self pausedPicturePTSFor:controller duration:&frameDuration renderClock:&renderClock
        source:&source diagnostics:YES];
    _originClock = clock;
    _originPTS = pts;
    _originFrameDuration = isfinite(pts) ? frameDuration : NAN;
    if (self.edgeBridge) _edgeOriginCover = ClipCoverImage(self.playerView);
    [self note:[NSString stringWithFormat:@"origin marked clock=%.9f pts=%.9f source=%@", clock, pts, source]];
    [self refresh];
}

- (double)originTarget { return isfinite(_originPTS) ? _originPTS : _originClock; }

- (void)updateRangeWithClock:(double)clock active:(BOOL)active paused:(BOOL)paused {
    if (active && isfinite(_undoMarkClock) && isfinite(clock) && fabs(clock - _undoMarkClock) >= ArrivalTolerance) {
        [self clearMarkUndo];
    }
    BOOL ready = active && !self.seeking && !_looping && !self.boundaryTrace && !self.markingPicture && !self.bookmarkJumpActive;
    BOOL hasRange = [self hasRange];
    BOOL timestampProbe = self.boundaryTrace.pictureSamples != nil;
    self.glassClipsReady = ready;
    self.glassStepsReady = ready && paused && self.back.enabled;
    BOOL canStartNewClip = hasRange && !self.pictureMarkMode;
    BOOL canUndo = paused && isfinite(_undoMarkClock) && fabs(clock - _undoMarkClock) < ArrivalTolerance;
    NSString *markTitle = timestampProbe ? @"读候选" : canUndo ? (_undoWasStart ? @"撤回起点" : @"撤回终点") :
        canStartNewClip ? @"新片段" : @"记时间";
    self.mark.accessibilityLabel = markTitle;
    NSString *jumpLabel = isfinite(_originClock) ? @"回到原点" : timestampProbe ? @"回候选" : @"跳始";
    SetPanelButtonState(self.jumpStart, NO, jumpLabel);
    SetPanelButtonState(self.compactJumpStart, NO, jumpLabel);
    BOOL hasOrigin = isfinite(_originClock);
    self.mark.enabled = !hasOrigin && active && isfinite(clock) && !self.seeking && !self.markingPicture &&
        (timestampProbe ? !self.candidateBusy : (ready && paused && (!hasRange || canStartNewClip)));
    NSString *originLabel = hasOrigin ? @"移除原点" : @"标记原点";
    SetPanelButtonState(self.originButton, hasOrigin, originLabel);
    SetPanelButtonState(self.compactOriginButton, hasOrigin, originLabel);
    self.originButton.enabled = self.compactOriginButton.enabled = ready && !isfinite(_firstMark) &&
        (hasOrigin || (paused && isfinite(clock)));
    self.endpointButton.enabled = ready && paused && [self canUpdateEndpointAt:clock];
    [self setMarkProgressVisible:active && isfinite(_firstMark) && !hasRange];
    BOOL timelineJump = active && (self.boundaryTrace.timeline || self.boundaryTrace.manualComparison) && !self.seeking;
    BOOL rangePlaying = active && _looping && !self.playingSavedClipID && _sampleInterval <= 0 && !_rangeStarting && !self.seeking;
    self.jumpEnd.hidden = !timelineJump;
    self.jumpEnd.enabled = timelineJump && hasRange;
    self.playRangeOnce.hidden = timelineJump;
    self.jumpStart.enabled = ((ready || timelineJump || rangePlaying) && isfinite(_firstMark)) ||
        (timestampProbe && active && !self.seeking && !self.candidateBusy && CMTIME_IS_NUMERIC(self.candidatePTS));
    if (hasOrigin && (ready || rangePlaying)) self.jumpStart.enabled = YES;
    if (self.bookmarkJumpActive) self.jumpStart.enabled = self.jumpEnd.enabled = NO;
    self.compactJumpStart.enabled = self.jumpStart.enabled;
    self.clear.enabled = ready && isfinite(_firstMark);
    self.playRangeOnce.enabled = hasRange && (ready || rangePlaying);
    SetPanelButtonState(self.playRangeOnce, rangePlaying, rangePlaying ? @"重播片段" : @"播片段");
    BOOL playingDraft = _looping && !self.playingSavedClipID;
    self.loop.enabled = (playingDraft && !self.seeking) || (ready && hasRange);
    SetPanelButtonState(self.loop, playingDraft, playingDraft ? @"停止" : @"区间循环");
    self.save.enabled = ready && hasRange;
    self.clips.enabled = active;
    for (UIButton *action in self.clipActions) {
        YTPanelButton *button = [action isKindOfClass:YTPanelButton.class] ? (YTPanelButton *)action : nil;
        BOOL playingThisClip = _looping && !_repeatRange && button.clipID.length &&
            [self.playingSavedClipID isEqualToString:button.clipID];
        if (button.clipID.length) SetPanelButtonState(button, playingThisClip, playingThisClip ? @"重播片段" : @"播放片段");
        action.enabled = ready;
    }
    for (UIButton *action in self.clipStepActions) action.enabled = ready && paused && self.back.enabled;
    for (UIButton *action in self.clipManagementActions) action.enabled = ready;
    for (UIButton *button in self.clipTransportActions) {
        SetPanelButtonState(button, ((YTPanelButton *)self.transportButton).showingActive, self.transportButton.accessibilityLabel);
        button.enabled = self.transportButton.enabled;
    }
    for (NSString *identifier in self.clipRepeatActions) {
        UIButton *button = self.clipRepeatActions[identifier];
        BOOL repeatingThisClip = _looping && _repeatRange && [identifier isEqualToString:self.playingSavedClipID];
        SetPanelButtonState(button, repeatingThisClip,
            repeatingThisClip ? @"停止循环播放" : @"循环播放片段");
        button.enabled = ready || (repeatingThisClip && !self.seeking);
    }
    if (timestampProbe) {
        self.range.text = CMTIME_IS_NUMERIC(self.candidatePTS) ?
            [NSString stringWithFormat:@"候选 %.6f s · 原画面 %@",
                CMTimeGetSeconds(self.candidatePTS), self.candidateNumber < 0 ? @"未识别" : [NSString stringWithFormat:@"%04ld", (long)self.candidateNumber]] :
            @"暂停后点「读候选」";
    } else if ([self hasPictureRange]) {
        self.range.text = [NSString stringWithFormat:@"始 %04ld · 终 %04ld · %@", (long)_firstNumber, (long)_lastNumber,
            self.pictureUsesRecordedTime ? @"暂停进度" : @"画面 PTS"];
    } else if (hasRange) {
        self.range.text = [NSString stringWithFormat:@"始 %.3f %@ · 终 %.3f %@",
            [self replayStart], [self usesBookmarkPTS:YES] ? @"PTS" : @"进度",
            [self replayEnd], [self usesBookmarkPTS:NO] ? @"PTS" : @"进度"];
    } else if (self.pictureMarkMode && _firstNumber >= 0) {
        self.range.text = [NSString stringWithFormat:@"已记 %04ld · %.3f s", (long)_firstNumber, _firstMark];
    } else if (isfinite(_firstMark)) {
        self.range.text = [NSString stringWithFormat:@"标记 %.3f s · 当前偏移 %+.3f s", _firstMark, clock - _firstMark];
    } else {
        self.range.text = @"暂停后按两次书签按钮确定区间";
    }
}

- (void)clearMarkUndo {
    _undoMarkClock = NAN;
    _undoWasStart = NO;
    _undoPreviousCover = nil;
}

- (void)undoLastMark {
    BOOL starts = _undoWasStart;
    if (starts && ![self hasRange]) {
        [self resetClipMarks];
    } else {
        if (starts) {
            // The second tap was earlier in the video. Keep the original mark as the sole start.
            _firstMark = _lastMark;
            _firstBookmarkPTS = _lastBookmarkPTS;
            _firstBookmarkDuration = _lastBookmarkDuration;
            _firstBookmarkImage = _lastBookmarkImage;
            _firstBookmarkNumber = _lastBookmarkNumber;
            _firstClipCover = _undoPreviousCover;
        }
        _lastMark = _lastBookmarkPTS = _lastBookmarkDuration = NAN;
        _lastBookmarkImage = nil;
        _lastBookmarkNumber = _lastNumber = -1;
        [self clearMarkUndo];
    }
    [self note:starts ? @"bookmark undo endpoint=start" : @"bookmark undo endpoint=end"];
    [self refresh];
}

- (void)markTime {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking || _looping || self.markingPicture || isfinite(_originClock)) return;
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    if (self.boundaryTrace.pictureSamples) {
        [self readPictureCandidate];
        return;
    }
    if (self.boundaryTrace || self.bookmarkJumpActive || !isfinite(clock) ||
        ![self pauseBasisFor:controller clock:clock playing:ReadFlag(controller, @"isPlaying")]) return;
    if (isfinite(_undoMarkClock) && fabs(clock - _undoMarkClock) < ArrivalTolerance) {
        [self undoLastMark];
        return;
    }
    if ([self hasRange]) {
        if (self.pictureMarkMode) return;
        [self resetClipMarks];
        [self note:@"new clip starts at current paused position"];
    }
    if (self.pictureMarkMode) {
        self.markingPicture = YES;
        self.result.text = @"正在识别标记画面的编号";
        [self refresh];
        __weak typeof(self) weakSelf = self;
        [self captureNumber:@"picture mark" completion:^(NSInteger frame) {
            YTTimeStepPanel *panel = weakSelf;
            panel.markingPicture = NO;
            if (![panel activePlayer] || !panel.pictureMarkMode) return;
            if (frame < 0) {
                panel.result.text = @"画面编号未读到 · 请再次标记";
            } else {
                [panel addPictureMark:frame clock:clock];
            }
            [panel refresh];
        }];
        return;
    }
    if (isfinite(_firstMark) && fabs(clock - _firstMark) <= 0.001) {
        self.result.text = @"请移动到另一个时间再标记";
        return;
    }
    double frameDuration, renderSeconds;
    NSString *source;
    double seconds = [self pausedPicturePTSFor:controller duration:&frameDuration
        renderClock:&renderSeconds source:&source diagnostics:YES];

    BOOL first = !isfinite(_firstMark), starts = first || clock < _firstMark;
    _undoMarkClock = clock;
    _undoWasStart = starts;
    _undoPreviousCover = !first && starts ? _firstClipCover : nil;
    if (!first && starts) {
        _lastMark = _firstMark;
        _lastBookmarkPTS = _firstBookmarkPTS;
        _lastBookmarkDuration = _firstBookmarkDuration;
        _lastBookmarkImage = _firstBookmarkImage;
        _lastBookmarkNumber = _firstBookmarkNumber;
    }
    if (starts) {
        _firstMark = clock;
        _firstClipCover = ClipCoverImage(self.playerView);
        _firstBookmarkPTS = seconds;
        _firstBookmarkDuration = isfinite(seconds) ? frameDuration : NAN;
        _firstBookmarkImage = nil;
        _firstBookmarkNumber = -1;
    } else {
        _lastMark = clock;
        _lastBookmarkPTS = seconds;
        _lastBookmarkDuration = isfinite(seconds) ? frameDuration : NAN;
        _lastBookmarkImage = nil;
        _lastBookmarkNumber = -1;
    }
    BOOL usePTS = [self usesBookmarkPTS:starts];
    [self note:[NSString stringWithFormat:@"bookmark mark endpoint=%@ recorded=%.9f renderClock=%.9f pts=%.9f candidateSource=%@ mode=%@",
        starts ? @"start" : @"end", clock, renderSeconds, seconds, source, usePTS ? @"sample-pts" : @"recorded-clock"]];
    self.result.text = usePTS ? @"已保存画面候选 PTS 和原进度" : @"未确认画面时间戳 · 按播放进度定位";
    if (self.bookmarkAudit) {
        self.markingPicture = YES;
        __weak typeof(self) weakSelf = self;
        [self captureNumber:starts ? @"bookmark start reference" : @"bookmark end reference"
            digest:YES completion:^(NSInteger number, NSData *digest) {
            YTTimeStepPanel *panel = weakSelf;
            if (!panel) return;
            panel.markingPicture = NO;
            if (starts) {
                panel->_firstBookmarkImage = digest;
                panel->_firstBookmarkNumber = number;
            } else {
                panel->_lastBookmarkImage = digest;
                panel->_lastBookmarkNumber = number;
            }
            [panel note:[NSString stringWithFormat:@"bookmark reference endpoint=%@ number=%ld image=%d",
                starts ? @"start" : @"end", (long)number, digest != nil]];
            [panel refresh];
        }];
    } else if (self.testNumbers.selected) {
        [self captureNumber:starts ? @"start mark" : @"end mark"];
    }
    [self refresh];
}

- (void)resetClipMarks {
    [self clearMarkUndo];
    [self resetBookmarkMetadata];
    _firstMark = _lastMark = NAN;
    _edgeSavedStart = _edgeSavedEnd = NAN;
    _edgeSaveFeedbackPending = NO;
    _firstNumber = _lastNumber = -1;
}

- (void)clearMarks {
    [self resetClipMarks];
    [self refresh];
}

- (void)addPictureMark:(NSInteger)frame clock:(double)clock {
    double pts = frame / self.pictureFPS;
    if (!isfinite(pts) || fabs(clock - pts) > 0.10) {
        self.result.text = @"编号与测试时间轴不符 · 请重试";
        [self note:[NSString stringWithFormat:@"picture mark rejected clock=%.7f number=%ld pts=%.9f",
            clock, (long)frame, pts]];
        return;
    }
    if (!isfinite(_firstMark)) {
        _firstMark = clock;
        _firstNumber = frame;
    } else {
        if (clock == _firstMark || frame == _firstNumber || (clock < _firstMark) != (frame < _firstNumber)) {
            self.result.text = @"请暂停到另一个编号再标记";
            return;
        }
        if (clock < _firstMark) {
            _lastMark = _firstMark;
            _lastNumber = _firstNumber;
            _firstMark = clock;
            _firstNumber = frame;
        } else {
            _lastMark = clock;
            _lastNumber = frame;
        }
    }
    self.result.text = [NSString stringWithFormat:@"已记 %04ld · 画面时间 %.6f s", (long)frame, pts];
    [self note:[NSString stringWithFormat:@"picture mark clock=%.7f number=%04ld replayPTS=%.9f",
        clock, (long)frame, pts]];
}

- (void)readPictureCandidate {
    YTPictureSamples *samples = self.boundaryTrace.pictureSamples;
    if (!samples || self.candidateBusy) return;
    AVSampleBufferRenderSynchronizer *sync = SynchronizerForReceiver(samples.renderer);
    CMTimebaseRef timebase = sync.timebase;
    CMTime clock = timebase ? CMTimebaseGetTime(timebase) : kCMTimeInvalid;
    double rate = timebase ? CMTimebaseGetEffectiveRate(timebase) : NAN;
    CMTime duration = kCMTimeInvalid;
    NSString *source = @"clock-not-paused";
    CMTime candidate = rate == 0 ? [samples candidateAt:clock duration:&duration source:&source] : kCMTimeInvalid;
    self.candidatePTS = candidate;
    self.candidateNumber = -1;
    self.candidateDigest = nil;
    NSUInteger run = self.boundaryRun, trial = ++self.candidateTrial;
    [self note:[NSString stringWithFormat:@"candidate trial=%lu clock=%.9f rate=%.6f chosen=%lld/%d %.9f duration=%.9f source=%@",
        (unsigned long)trial, CMTimeGetSeconds(clock), rate, (long long)candidate.value, candidate.timescale,
        CMTimeGetSeconds(candidate), CMTimeGetSeconds(duration), source]];
    self.candidateBusy = YES;
    __weak typeof(self) weakSelf = self;
    [self captureNumber:[NSString stringWithFormat:@"candidate #%lu original", (unsigned long)trial]
        digest:YES completion:^(NSInteger frame, NSData *digest) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        panel.candidateBusy = NO;
        panel.candidateNumber = frame;
        panel.candidateDigest = digest;
        [panel note:[NSString stringWithFormat:@"candidate trial=%lu originalNumber=%ld", (unsigned long)trial, (long)frame]];
        if (!isfinite(rate) || rate != 0) panel.result.text = @"渲染时钟尚未停稳或不可用 · 请重试";
        else if ([source isEqualToString:@"seek-settling"]) panel.result.text = @"跳转刚发生 · 停稳后再读";
        else panel.result.text = CMTIME_IS_NUMERIC(candidate) ? @"已记录候选 · 点「回候选」验证" : @"样本数据不足 · 可播放一小段再读";
        [panel refresh];
    }];
    [self refresh];
}

- (void)replayPictureCandidate {
    UIViewController *controller = [self activePlayer];
    if (!controller || !self.boundaryTrace.pictureSamples || self.candidateBusy ||
        !CMTIME_IS_NUMERIC(self.candidatePTS)) return;
    double pts = CMTimeGetSeconds(self.candidatePTS);
    double duration = ReadTime(controller, @"currentVideoTotalMediaTime");
    double away = pts + 0.8 < duration ? pts + 0.8 : pts - 0.8;
    if (!isfinite(away) || away < 0 || away >= duration) {
        self.result.text = @"视频太短，无法执行回跳对照";
        return;
    }
    NSUInteger run = self.boundaryRun, trial = self.candidateTrial;
    NSInteger original = self.candidateNumber;
    NSData *originalDigest = self.candidateDigest;
    self.candidateBusy = YES;
    __weak typeof(self) weakSelf = self;
    [self seek:away label:@"candidate move away" forcePause:YES completion:^(BOOL moved) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        if (!moved) {
            panel.candidateBusy = NO;
            panel.result.text = @"未确认已离开候选位置 · 请重试";
            [panel refresh];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 430 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *ready = weakSelf;
            if (!ready || ready.boundaryRun != run) return;
            [ready captureNumber:[NSString stringWithFormat:@"candidate #%lu away", (unsigned long)trial]
                digest:YES completion:^(NSInteger awayNumber, NSData *awayDigest) {
                YTTimeStepPanel *observed = weakSelf;
                if (!observed || observed.boundaryRun != run) return;
                [observed seek:pts label:@"candidate return to PTS" forcePause:YES completion:^(BOOL arrived) {
                    YTTimeStepPanel *returned = weakSelf;
                    if (!returned || returned.boundaryRun != run) return;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        YTTimeStepPanel *settled = weakSelf;
                        if (!settled || settled.boundaryRun != run) return;
                        [settled captureNumber:[NSString stringWithFormat:@"candidate #%lu returned", (unsigned long)trial]
                            digest:YES completion:^(NSInteger frame, NSData *returnedDigest) {
                            YTTimeStepPanel *current = weakSelf;
                            if (!current || current.boundaryRun != run) return;
                            current.candidateBusy = NO;
                            NSString *verdict = !arrived || original < 0 || awayNumber < 0 || frame < 0 || awayNumber == original ?
                                @"unverified" : original == frame ? @"match" : @"mismatch";
                            BOOL comparable = ComparablePictureDigests(originalDigest, awayDigest) &&
                                ComparablePictureDigests(originalDigest, returnedDigest);
                            BOOL awayDiffers = comparable && ![originalDigest isEqualToData:awayDigest];
                            BOOL returnIdentical = comparable && [originalDigest isEqualToData:returnedDigest];
                            NSString *image = !arrived || !comparable ? @"unavailable" :
                                !awayDiffers ? @"away-identical" : returnIdentical ? @"exact-image" : @"different-pixels";
                            [current note:[NSString stringWithFormat:@"candidate trial=%lu result=%@ arrived=%d original=%ld away=%ld returned=%ld target=%.9f image=%@",
                                (unsigned long)trial, verdict, arrived, (long)original, (long)awayNumber, (long)frame, pts, image]];
                            if (!arrived) current.result.text = @"回跳进度未确认";
                            else if (original >= 0 && awayNumber >= 0 && frame >= 0 && awayNumber != original) {
                                current.result.text = [NSString stringWithFormat:@"%04ld → %04ld · %@",
                                    (long)original, (long)frame, original == frame ? @"编号一致" : @"编号不一致"];
                            } else if (!comparable) current.result.text = @"已回跳 · 画面格式或读回结果不可比";
                            else if (!awayDiffers) current.result.text = @"跳开后画面相同 · 本轮无法判断";
                            else current.result.text = returnIdentical ? @"回跳画面像素一致" : @"回跳画面像素有差异";
                            [current refresh];
                        }];
                    });
                }];
            }];
        });
    }];
    [self refresh];
}

- (void)sampleComparisonPicture:(CADisplayLink *)link {
    double elapsed = CACurrentMediaTime() - self.comparisonRequested;
    if (![self activePlayer] || !self.boundaryTrace.manualComparison || !self.window || elapsed >= 0.9) {
        [link invalidate];
        self.comparisonLink = nil;
        self.bookmarkJumpActive = NO;
        [self refresh];
        return;
    }
    double sinceSeek = self.comparisonSeekAt ? CACurrentMediaTime() - self.comparisonSeekAt : -1;
    BOOL settled = sinceSeek >= 0.42;
    if (!settled && (sinceSeek > 0.30 || self.comparisonTicks >= (self.boundaryTrace.flushFirst ? 44 : 20))) return;
    NSString *moment = [NSString stringWithFormat:@"flash #%lu %@ tick=%lu elapsedMs=%.2f seekMs=%.2f displayTick=%.6f nextTick=%.6f",
        (unsigned long)self.bookmarkJump, settled ? @"settled" : @"readback", (unsigned long)++self.comparisonTicks,
        elapsed * 1000, self.comparisonSeekAt ? sinceSeek * 1000 : NAN, link.timestamp, link.targetTimestamp];
    [self captureNumber:moment completion:nil];
    if (settled) {
        [link invalidate];
        self.comparisonLink = nil;
        self.bookmarkJumpActive = NO;
        self.result.text = @"本次跳转记录完成";
        [self refresh];
    }
}

- (void)dispatchComparisonSeek:(double)target label:(NSString *)label {
    self.comparisonSeekAt = CACurrentMediaTime();
    [self.boundaryTrace recordEvent:[NSString stringWithFormat:@"comparison calls seek target=%.9f", target]];
    [self seek:target label:label forcePause:YES completion:nil];
}

- (void)cancelOrderedComparison:(NSString *)reason {
    [self.boundaryTrace recordEvent:[@"order cancelled " stringByAppendingString:reason]];
    [self.comparisonLink invalidate];
    self.comparisonLink = nil;
    self.bookmarkJumpActive = NO;
    [self note:[@"flush-first skipped seek: " stringByAppendingString:reason]];
    self.result.text = @"清队列顺序未确认 · 未跳转";
    [self refresh];
}

- (void)flushBeforeComparisonSeek:(double)target label:(NSString *)label controller:(UIViewController *)controller {
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    FindReadbackLayers(self.playerView.layer, layers, 0);
    CALayer *layer = layers.count == 1 ? layers.firstObject : nil;
    id renderer = ReadObject(layer, @"sampleBufferRenderer");
    id video = ReadObject(controller, @"activeVideo");
    AVSampleBufferRenderSynchronizer *sync = SynchronizerForReceiver(renderer) ?: SynchronizerForReceiver(layer);
    CMTimebaseRef timebase = sync.timebase;
    double origin = ReadTime(controller, @"currentVideoMediaTime");
    double renderOrigin = timebase ? CMTimeGetSeconds(CMTimebaseGetTime(timebase)) : NAN;
    if (!renderer || !video || !RendererFlushMethod(object_getClass(renderer)) || !isfinite(origin) ||
        !isfinite(renderOrigin) || CMTimebaseGetEffectiveRate(timebase) != 0) {
        [self cancelOrderedComparison:@"paused clock or flush interface unavailable"];
        return;
    }
    NSUInteger run = self.boundaryRun, jump = self.bookmarkJump;
    self.result.text = @"等待渲染器清完旧队列";
    [self.boundaryTrace recordEvent:[NSString stringWithFormat:@"order flush request renderer=%p keepPicture=1 oldRenderClock=%.9f",
        renderer, renderOrigin]];
    __weak typeof(self) weakSelf = self;
    __weak id weakVideo = video, weakRenderer = renderer;
    __weak CALayer *weakLayer = layer;
    __weak AVSampleBufferRenderSynchronizer *weakSync = sync;
    __block BOOL pending = YES;
    void (^finished)(void) = ^{
        CFTimeInterval callbackAt = CACurrentMediaTime();
        dispatch_async(dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!pending || !panel || panel.boundaryRun != run || panel.bookmarkJump != jump) return;
            pending = NO;
            UIViewController *current = [panel activePlayer];
            id currentRenderer = weakRenderer;
            AVSampleBufferRenderSynchronizer *currentSync = weakSync;
            CMTimebaseRef currentBase = currentSync.timebase;
            double actual = currentBase ? CMTimeGetSeconds(CMTimebaseGetTime(currentBase)) : NAN;
            double progress = ReadTime(current, @"currentVideoMediaTime");
            id previousVideo = weakVideo;
            BOOL stillPaused = current && previousVideo && ReadObject(current, @"activeVideo") == previousVideo &&
                ReadFlag(current, @"isPlaying") != 1 && currentRenderer &&
                ReadObject(weakLayer, @"sampleBufferRenderer") == currentRenderer &&
                (SynchronizerForReceiver(currentRenderer) ?: SynchronizerForReceiver(weakLayer)) == currentSync &&
                currentBase && CMTimebaseGetEffectiveRate(currentBase) == 0 && isfinite(actual) &&
                fabs(actual - renderOrigin) <= 0.001 && isfinite(progress) && fabs(progress - origin) <= 0.001;
            [panel.boundaryTrace recordEvent:[NSString stringWithFormat:
                @"order flush completion callbackAt=%.6f oldRenderClock=%.9f currentRenderClock=%.9f samePausedSource=%d",
                callbackAt, renderOrigin, actual, stillPaused]];
            if (!stillPaused) {
                [panel cancelOrderedComparison:@"video, renderer or paused clock changed"];
                return;
            }
            [panel captureNumber:[NSString stringWithFormat:@"flash #%lu after flush before seek", (unsigned long)jump] completion:nil];
            [panel dispatchComparisonSeek:target label:label];
        });
    };
    ((void (*)(id, SEL, BOOL, void (^)(void)))objc_msgSend)(renderer, RendererFlushSelector(), NO, finished);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (!pending || !panel || panel.boundaryRun != run || panel.bookmarkJump != jump) return;
        pending = NO;
        [panel cancelOrderedComparison:@"flush completion timed out"];
    });
}

- (void)compareBookmark:(BOOL)start target:(double)target label:(NSString *)label {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking || !isfinite(target)) return;
    [self refreshTimelineReceivers];
    ++self.bookmarkJump;
    self.comparisonTicks = 0;
    self.bookmarkJumpActive = YES;
    YTBoundaryTrace *trace = self.boundaryTrace;
    BOOL ordered = trace.flushFirst && !start;
    NSString *mode = trace.flushFirst ? @"先清队列" : trace.sampleHold ? @"暂存" : @"原样";
    self.comparisonBadge = [NSString stringWithFormat:@"%@ #%lu · %@", mode, (unsigned long)self.bookmarkJump,
        start ? @"跳始" : @"跳终"];
    NSString *phase = [NSString stringWithFormat:@"flash #%lu %@", (unsigned long)self.bookmarkJump, start ? @"start" : @"end"];
    [trace begin:phase label:label];
    double origin = ReadTime(controller, @"currentVideoMediaTime");
    YTBookmarkScope *scope = objc_getAssociatedObject(self.playerView, &ScopedBookmarkKey);
    id video = ReadObject(controller, @"activeVideo");
    id renderer = self.bookmarkSamples.renderer;
    NSString *submitted;
    @synchronized (scope) {
        BOOL bound = ScopeIsCurrent(scope) && scope.video == video && renderer && scope.renderer == renderer && !scope.awaitingSource;
        YTPictureSamples *history = bound ? scope.history : self.bookmarkSamples;
        submitted = [NSString stringWithFormat:@"history=%@ renderer=%p %@", bound ? @"scoped" : history ? @"panel" : @"unavailable",
            renderer, [history submissionsFrom:origin to:target] ?: @""];
    }
    [self note:[NSString stringWithFormat:@"%@ %@", phase, submitted]];
    [self captureNumber:[phase stringByAppendingString:@" before"] completion:nil];
    self.comparisonRequested = CACurrentMediaTime();
    self.comparisonSeekAt = 0;
    [trace recordEvent:[NSString stringWithFormat:@"request hostTime=%.6f from=%.9f target=%.9f hold=%d flushFirst=%d",
        self.comparisonRequested, origin, target, trace.sampleHold != nil, ordered]];
    if (!ordered) [self dispatchComparisonSeek:target label:label];
    if (self.boundaryTrace != trace) return;
    self.comparisonLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(sampleComparisonPicture:)];
    self.comparisonLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    [self.comparisonLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    if (ordered) {
        [self refresh];
        if (self.boundaryTrace == trace) [self flushBeforeComparisonSeek:target label:label controller:controller];
    }
}

- (void)jumpBookmark:(BOOL)start label:(NSString *)label {
    if (self.bookmarkJumpActive || self.seeking || (start ? !isfinite(_firstMark) : ![self hasRange])) return;
    double target = start ? [self replayStart] : [self replayEnd];
    if (self.boundaryTrace.manualComparison) {
        [self compareBookmark:start target:target label:label];
        return;
    }
    if (!self.bookmarkAudit || self.pictureMarkMode) {
        [self seek:target label:label forcePause:YES completion:nil];
        return;
    }
    NSData *expected = start ? _firstBookmarkImage : _lastBookmarkImage;
    NSInteger expectedNumber = start ? _firstBookmarkNumber : _lastBookmarkNumber;
    NSUInteger jump = ++self.bookmarkJump, run = self.boundaryRun;
    self.bookmarkJumpActive = YES;
    __weak typeof(self) weakSelf = self;
    __block NSData *origin = nil;
    __block NSInteger originNumber = -1;
    __block BOOL arrived = NO;
    [self captureNumber:[NSString stringWithFormat:@"bookmark jump #%lu before", (unsigned long)jump]
        digest:YES completion:^(NSInteger number, NSData *image) {
        originNumber = number;
        origin = image;
    }];
    CFTimeInterval request = CACurrentMediaTime();
    [self note:[NSString stringWithFormat:@"bookmark jump #%lu endpoint=%@ target=%.9f mode=%@ hold=%d",
        (unsigned long)jump, start ? @"start" : @"end", target, [self usesBookmarkPTS:start] ? @"sample-pts" : @"recorded-clock",
        self.boundaryTrace.sampleHold != nil]];
    [self seek:target label:label forcePause:YES completion:^(BOOL ok) { arrived = ok; }];
    dispatch_group_t group = self.pictureWork;
    for (NSNumber *delay in @[@16, @32, @55, @85, @125, @175, @220, @550]) {
        dispatch_group_enter(group);
        dispatch_time_t at = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, delay.doubleValue / 1000.0 -
            (CACurrentMediaTime() - request)) * NSEC_PER_SEC));
        dispatch_after(at, dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel || panel.boundaryRun != run || panel.bookmarkJump != jump || ![panel activePlayer]) {
                if (panel && panel.bookmarkJump == jump) {
                    panel.bookmarkJumpActive = NO;
                    [panel refresh];
                }
                dispatch_group_leave(group);
                return;
            }
            BOOL final = delay.intValue == 550;
            double elapsed = (CACurrentMediaTime() - request) * 1000;
            [panel captureNumber:[NSString stringWithFormat:@"bookmark jump #%lu +%@ms", (unsigned long)jump, delay]
                digest:YES completion:^(NSInteger number, NSData *image) {
                YTTimeStepPanel *current = weakSelf;
                if (!current || current.boundaryRun != run || current.bookmarkJump != jump) return;
                BOOL canCompareTarget = ComparablePictureDigests(expected, image);
                BOOL canCompareOrigin = ComparablePictureDigests(origin, image);
                BOOL targetImage = canCompareTarget && [expected isEqualToData:image];
                BOOL originImage = canCompareOrigin && [origin isEqualToData:image];
                BOOL targetNumber = expectedNumber >= 0 && number == expectedNumber;
                BOOL sameOriginNumber = originNumber >= 0 && number == originNumber;
                BOOL numberComparable = number >= 0 && expectedNumber >= 0 && originNumber >= 0;
                NSString *observed = targetNumber || targetImage ? @"target" : sameOriginNumber || originImage ? @"origin" :
                    numberComparable || (canCompareTarget && canCompareOrigin) ? @"other" : @"unavailable";
                [current note:[NSString stringWithFormat:@"bookmark jump #%lu sample phase=%@ elapsedMs=%.2f number=%ld expected=%ld origin=%ld observed=%@ targetPixels=%@ originPixels=%@",
                    (unsigned long)jump, final ? @"settled" : @"early", elapsed, (long)number, (long)expectedNumber, (long)originNumber, observed,
                    !canCompareTarget ? @"unavailable" : targetImage ? @"same" : @"different",
                    !canCompareOrigin ? @"unavailable" : originImage ? @"same" : @"different"]];
                if (!final) return;
                current.bookmarkJumpActive = NO;
                if (!arrived) current.result.text = @"回跳进度未确认";
                else if (expectedNumber >= 0 && number >= 0) current.result.text = [NSString stringWithFormat:@"%04ld → %04ld · %@",
                    (long)expectedNumber, (long)number, targetNumber ? @"编号一致" : @"编号不同"];
                else if (canCompareTarget) current.result.text = targetImage ? @"回跳画面像素一致" : @"回跳画面像素不同";
                else current.result.text = @"已回跳 · 无可比较的书签参考画面";
                [current refresh];
            }];
            dispatch_group_leave(group);
        });
    }
    [self refresh];
}

- (void)goStart {
    if (isfinite(_originClock)) {
        if (self.seeking || self.boundaryTrace || self.bookmarkJumpActive || ![self activePlayer]) return;
        [self note:@"jump to origin input"];
        if ([self playbackIsRunning]) [self rewindWhilePlayingAndPause:YES];
        else [self seek:[self originTarget] label:@"jump start" forcePause:YES completion:nil];
        return;
    }
    [self note:@"jump start input"];
    if (self.boundaryTrace.pictureSamples) {
        [self replayPictureCandidate];
        return;
    }
    NSString *label = [self hasPictureRange] ?
        [NSString stringWithFormat:@"picture jump start method=%@ expected=%04ld", [self usesPicturePosition] ? @"picture-pts" : @"recorded-clock", (long)_firstNumber] :
        @"jump start";
    if (!self.boundaryTrace && !self.seeking && isfinite(_firstMark) && [self playbackIsRunning]) {
        [self rewindWhilePlayingAndPause:YES];
        return;
    }
    if (_looping && !self.seeking) [self stopLoop:@"jump to start"];
    [self jumpBookmark:YES label:label];
}

- (void)goEnd {
    NSString *label = [self hasPictureRange] ?
        [NSString stringWithFormat:@"picture jump end method=%@ expected=%04ld", [self usesPicturePosition] ? @"picture-pts" : @"recorded-clock", (long)_lastNumber] :
        @"jump end";
    [self jumpBookmark:NO label:label];
}

- (void)finishBoundary:(NSString *)reason {
    YTBoundaryTrace *trace = self.boundaryTrace;
    if (!trace) return;
    [self.timelineTimer invalidate];
    self.timelineTimer = nil;
    [self.comparisonLink invalidate];
    self.comparisonLink = nil;
    if (trace.manualComparison) self.bookmarkJumpActive = NO;
    self.comparisonBadge = nil;
    YTSampleHold *hold = trace.sampleHold;
    if (hold) {
        [hold finishReplaying:[self holdRendererIsCurrent:hold] reason:@"probe stopped"];
        NSString *holdEvents = [hold snapshot];
        if (holdEvents.length) [self.log appendFormat:@"-- held sample events --\n%@\n-- end held sample events --\n", holdEvents];
    }
    for (id receiver in self.boundaryReceivers) {
        if (objc_getAssociatedObject(receiver, &BoundaryTraceKey) == trace) {
            objc_setAssociatedObject(receiver, &BoundaryTraceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    [trace stop];
    NSString *events = [trace snapshot];
    if (events.length) [self.log appendFormat:@"-- enqueue events (monotonic timestamps) --\n%@\n-- end enqueue events --\n", events];
    else [self note:@"boundary probe: no enqueue events observed"];
    self.boundaryRun++;
    self.boundaryTrace = nil;
    self.boundaryReceivers = nil;
    if (self.seeking && !trace.timeline) {
        self.seekToken++;
        self.seeking = NO;
    }
    [self note:[@"boundary probe end: " stringByAppendingString:reason]];
    self.result.text = reason;
}

- (void)runBoundaryTargets:(NSArray<NSNumber *> *)targets index:(NSUInteger)index run:(NSUInteger)run {
    if (self.boundaryRun != run || !self.boundaryTrace) return;
    if (index == 2 * targets.count) {
        [self finishBoundary:@"探查完成 · 可导出日志"];
        [self refresh];
        return;
    }
    NSNumber *target = targets[index % targets.count];
    NSString *label = [NSString stringWithFormat:@"boundary #%lu", (unsigned long)index + 1];
    __weak typeof(self) weakSelf = self;
    [self seek:10.0 label:[label stringByAppendingString:@" anchor"] forcePause:YES completion:^(BOOL anchored) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        if (!anchored) {
            [panel finishBoundary:@"未到达 10 秒起点 · 探查结束"];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 430 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *ready = weakSelf;
            if (!ready || ready.boundaryRun != run) return;
            [ready seek:target.doubleValue label:[label stringByAppendingString:@" test"] forcePause:YES completion:^(BOOL arrived) {
                YTTimeStepPanel *current = weakSelf;
                if (!current || current.boundaryRun != run) return;
                if (!arrived) [current note:[label stringByAppendingString:@" target clock not confirmed"]];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 430 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    [weakSelf runBoundaryTargets:targets index:index + 1 run:run];
                });
            }];
        });
    }];
}

- (BOOL)bindBoundaryTraceFor:(UIViewController *)controller flash:(BOOL)flash marking:(BOOL)marking {
    return [self bindBoundaryTraceFor:controller flash:flash marking:marking manual:NO];
}

- (BOOL)bindBoundaryTraceFor:(UIViewController *)controller flash:(BOOL)flash marking:(BOOL)marking manual:(BOOL)manual {
    if (!controller || self.boundaryTrace || self.seeking || self.markingPicture || _looping) return NO;
    double fps = [self readSelectedFPSFor:controller];
    double duration = ReadTime(controller, @"currentVideoTotalMediaTime");
    if (!isfinite(duration) || duration <= 0 || (!manual &&
        (!isfinite(fps) || fabs(fps - 30) > 0.1 || duration <= 10 || (flash && fabs(duration - 20) > 0.2)))) {
        self.result.text = manual ? @"当前视频的时长不可用" : @"请在原来的 20 秒、30 fps 编号视频上运行";
        return NO;
    }
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    FindReadbackLayers(self.playerView.layer, layers, 0);
    CALayer *layer = layers.count == 1 ? layers.firstObject : nil;
    id renderer = ReadObject(layer, @"sampleBufferRenderer");
    NSMutableArray *receivers = [NSMutableArray array];
    if (LayerEnqueueHook && layer) [receivers addObject:layer];
    if (RendererEnqueueHook && renderer) [receivers addObject:renderer];
    if ((flash || manual) && !(RendererEnqueueHook && renderer)) {
        self.result.text = @"找不到视频样本入口 · 无法运行对照";
        [self note:@"flash probe refused: renderer enqueue unavailable"];
        return NO;
    }
    self.boundaryTrace = [YTBoundaryTrace new];
    self.boundaryTrace.flashMarking = marking;
    self.boundaryTrace.manualComparison = manual;
    self.boundaryReceivers = receivers;
    for (id receiver in receivers) {
        objc_setAssociatedObject(receiver, &BoundaryTraceKey, self.boundaryTrace, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self note:[NSString stringWithFormat:@"probe routes layer=%@ renderer=%@ hooks=%d/%d",
        layer ? NSStringFromClass(layer.class) : @"-", renderer ? NSStringFromClass([renderer class]) : @"-",
        LayerEnqueueHook, RendererEnqueueHook]];
    return YES;
}

- (void)startBoundary:(NSArray<NSNumber *> *)targets group:(NSString *)group {
    if (![self bindBoundaryTraceFor:[self activePlayer] flash:NO marking:NO]) return;
    [self note:[NSString stringWithFormat:@"boundary probe start group=%@ anchor=10.0 repeats=2 targets=%@", group, targets]];
    [self runBoundaryTargets:targets index:0 run:++self.boundaryRun];
    [self refresh];
}

- (void)prepareLateFlashForRun:(NSUInteger)run completion:(void (^)(BOOL))completion {
    UIViewController *controller = [self activePlayer];
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    FindReadbackLayers(self.playerView.layer, layers, 0);
    CALayer *layer = layers.count == 1 ? layers.firstObject : nil;
    id renderer = ReadObject(layer, @"sampleBufferRenderer");
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    if (!controller || !isfinite(clock) || fabs(clock - 179.0 / 30.0) > ArrivalTolerance ||
        !renderer || ![self.boundaryReceivers containsObject:renderer] || !RendererFlushMethod(object_getClass(renderer))) {
        [self note:@"late flush not started: source clock or renderer unavailable"];
        completion(NO);
        return;
    }
    YTBoundaryTrace *trace = self.boundaryTrace;
    [trace begin:@"preseek late guard" label:LateFlashLabel];
    [self captureNumber:@"late guard before flush"];
    [self note:@"late flush request removeImage=0"];
    self.result.text = @"跳终前清理旧队列";
    __block BOOL pending = YES;
    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakController = controller;
    __weak CALayer *weakLayer = layer;
    __weak id weakRenderer = renderer;
    void (^flushed)(void) = ^{
        CFTimeInterval stamp = CACurrentMediaTime();
        dispatch_async(dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!pending || !panel || panel.boundaryRun != run) return;
            pending = NO;
            UIViewController *current = [panel activePlayer];
            double currentClock = ReadTime(current, @"currentVideoMediaTime");
            BOOL stillPausedThere = current && current == weakController && ReadFlag(current, @"isPlaying") != 1 &&
                isfinite(currentClock) && fabs(currentClock - clock) <= 0.001 &&
                weakRenderer && ReadObject(weakLayer, @"sampleBufferRenderer") == weakRenderer;
            [panel note:[NSString stringWithFormat:@"late flush completed %.6f samePausedSource=%d", stamp, stillPausedThere]];
            if (stillPausedThere) [panel captureNumber:@"late guard after flush"];
            completion(stillPausedThere);
        });
    };
    ((void (*)(id, SEL, BOOL, void (^)(void)))objc_msgSend)(renderer, RendererFlushSelector(), NO, flushed);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (!pending || !panel || panel.boundaryRun != run) return;
        pending = NO;
        [panel note:@"late flush timeout"];
        completion(NO);
    });
}

- (BOOL)holdRendererIsCurrent:(YTSampleHold *)hold {
    if (!hold.renderer || ![self activePlayer]) return NO;
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    FindReadbackLayers(self.playerView.layer, layers, 0);
    return layers.count == 1 && ReadObject(layers.firstObject, @"sampleBufferRenderer") == hold.renderer;
}

- (BOOL)enableSampleHold {
    UIViewController *controller = [self activePlayer];
    Class cls = NSClassFromString(@"AVSampleBufferVideoRenderer");
    id renderer = self.boundaryReceivers.lastObject;
    if (!controller || !PlayerPlayHook || !PlayerSeekHook || !cls || ![renderer isKindOfClass:cls]) {
        [self note:@"hold unavailable: player callbacks or renderer missing"];
        [self finishBoundary:@"暂存接口不可用 · 对照终止"];
        [self refresh];
        return NO;
    }
    YTSampleHold *hold = [YTSampleHold new];
    hold.renderer = renderer;
    hold.dynamic = self.boundaryTrace.manualComparison;
    self.boundaryTrace.sampleHold = hold;
    [self refreshTimelineReceivers];
    return YES;
}

- (BOOL)sampleHoldReady {
    YTSampleHold *hold = self.boundaryTrace.sampleHold;
    return !hold || ([self holdRendererIsCurrent:hold] && [hold isReady]);
}

- (void)runFlashLeg:(NSUInteger)leg run:(NSUInteger)run {
    if (self.boundaryRun != run || !self.boundaryTrace) return;
    if (leg == 7) {
        [self finishBoundary:@"闪帧对照完成 · 可导出日志"];
        [self refresh];
        return;
    }
    BOOL start = leg % 2 == 1;
    if (leg && !start && ![self sampleHoldReady]) {
        [self finishBoundary:@"未暂存到完整对照样本 · 对照终止"];
        [self refresh];
        return;
    }
    double target = (start ? 179.0 : 236.0) / 30.0;
    BOOL late = leg && !start && self.boundaryTrace.lateFlash;
    NSString *label = start ? FlashStartLabel : (late ? LateFlashLabel : (leg ? @"flash end" : @"flash anchor"));
    [self note:[NSString stringWithFormat:@"flash leg=%lu %@", (unsigned long)leg, label]];
    __weak typeof(self) weakSelf = self;
    void (^afterSeek)(BOOL) = ^(BOOL arrived) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        if (!arrived) {
            [panel finishBoundary:@"未确认到达目标 · 闪帧对照终止"];
            [panel refresh];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 430 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [weakSelf runFlashLeg:leg + 1 run:run];
        });
    };
    if (!late) {
        [self seek:target label:label forcePause:YES completion:afterSeek];
        return;
    }
    [self prepareLateFlashForRun:run completion:^(BOOL ready) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        if (ready) [panel seek:target label:label forcePause:YES completion:afterSeek];
        else {
            [panel finishBoundary:@"未确认清队列 · 对照终止"];
            [panel refresh];
        }
    }];
}

- (void)startFlashMarking:(BOOL)marking late:(BOOL)late hold:(BOOL)hold {
    if (![self bindBoundaryTraceFor:[self activePlayer] flash:YES marking:marking]) return;
    if (hold && ![self enableSampleHold]) return;
    self.boundaryTrace.lateFlash = late;
    [self note:[NSString stringWithFormat:@"flash probe start marking=%d late=%d hold=%d repeats=3 start=179 end=236 markedWindow=180..209", marking, late, hold]];
    [self runFlashLeg:0 run:++self.boundaryRun];
    [self refresh];
}

- (void)finishResumeProbe:(NSString *)reason {
    [self finishBoundary:reason];
    [self refresh];
}

- (void)watchNativeResume:(NSUInteger)run from:(double)baseline deadline:(CFTimeInterval)deadline {
    if (self.boundaryRun != run || !self.boundaryTrace) return;
    UIViewController *controller = [self activePlayer];
    if (!controller || CACurrentMediaTime() >= deadline) {
        [self finishResumeProbe:controller ? @"等待原生播放超时 · 请重试" : @"播放器已切换"];
        return;
    }
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    __weak typeof(self) weakSelf = self;
    if (!isfinite(clock) || fabs(clock - baseline) <= 0.001) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [weakSelf watchNativeResume:run from:baseline deadline:deadline];
        });
        return;
    }
    if (clock < baseline || clock - baseline > 0.25) {
        [self note:[NSString stringWithFormat:@"native resume unexpected clock change %.7f → %.7f", baseline, clock]];
        [self finishResumeProbe:@"播放进度偏离 179 · 请重试"];
        return;
    }
    YTSampleHold *hold = self.boundaryTrace.sampleHold;
    if (hold && !hold.returnedBeforePlay) {
        [self note:@"resume comparison invalid: no replay observed before native play"];
        [self finishResumeProbe:@"未在原生播放前交还样本 · 对照终止"];
        return;
    }
    [self note:[NSString stringWithFormat:@"native resume clock advanced %.7f → %.7f", baseline, clock]];
    [self.boundaryTrace begin:@"native resume" label:@"native resume"];
    self.result.text = @"正在记录续播画面 · 请保持播放";
    [self captureNumber:@"native resume +0ms"];
    for (NSNumber *delay in @[@17, @34, @51, @68, @85, @102, @136, @170, @240, @340, @500, @700, @900, @1050, @1250]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel || panel.boundaryRun != run) return;
            [panel captureNumber:[NSString stringWithFormat:@"native resume +%@ms", delay]];
            if (delay.intValue == 1250) [panel finishResumeProbe:@"续播对照完成 · 可导出日志"];
        });
    }
}

- (void)prepareNativeResume:(NSUInteger)run {
    if (self.boundaryRun != run || !self.boundaryTrace) return;
    __weak typeof(self) weakSelf = self;
    [self captureNumber:@"native resume baseline" completion:^(NSInteger frame) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        if (frame != 179) {
            [panel finishResumeProbe:@"未读到画面 0179 · 续播对照终止"];
            return;
        }
        double clock = ReadTime([panel activePlayer], @"currentVideoMediaTime");
        if (!isfinite(clock) || fabs(clock - 179.0 / 30.0) > ArrivalTolerance) {
            [panel finishResumeProbe:@"未停在 179 · 续播对照终止"];
            return;
        }
        if (![panel sampleHoldReady]) {
            [panel finishResumeProbe:@"未暂存到完整对照样本 · 对照终止"];
            return;
        }
        [panel.boundaryTrace begin:@"native resume waiting" label:@"native resume waiting"];
        [panel note:[NSString stringWithFormat:@"native resume armed at %.7f number=0179", clock]];
        panel.result.text = @"已停在 0179 · 请点 YouTube 原生播放键";
        [panel watchNativeResume:run from:clock deadline:CACurrentMediaTime() + 15.0];
    }];
}

- (void)startNativeResumeMarking:(BOOL)marking hold:(BOOL)hold {
    if (![self bindBoundaryTraceFor:[self activePlayer] flash:YES marking:marking]) return;
    if (hold && ![self enableSampleHold]) return;
    NSUInteger run = ++self.boundaryRun;
    [self note:[NSString stringWithFormat:@"native resume probe start marking=%d hold=%d anchor=236 start=179 markedWindow=180..209", marking, hold]];
    __weak typeof(self) weakSelf = self;
    [self seek:236.0 / 30.0 label:@"resume anchor" forcePause:YES completion:^(BOOL anchored) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        if (!anchored) {
            [panel finishResumeProbe:@"未到达 236 · 续播对照终止"];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 430 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *ready = weakSelf;
            if (!ready || ready.boundaryRun != run) return;
            [ready seek:179.0 / 30.0 label:FlashStartLabel forcePause:YES completion:^(BOOL arrived) {
                YTTimeStepPanel *current = weakSelf;
                if (!current || current.boundaryRun != run) return;
                if (!arrived) {
                    [current finishResumeProbe:@"未到达 179 · 续播对照终止"];
                    return;
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 430 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    [weakSelf prepareNativeResume:run];
                });
            }];
        });
    }];
    [self refresh];
}

- (void)noteRenderCandidates:(id)receiver {
    if (!receiver) return;
    NSMutableOrderedSet<NSString *> *matches = [NSMutableOrderedSet orderedSet];
    for (Class cls = object_getClass(receiver); cls && cls != NSObject.class && cls != UIView.class && cls != CALayer.class;
         cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned i = 0; i < count && matches.count < 40; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"decode"] || [lower containsString:@"present"] ||
                [lower containsString:@"timebase"] || [lower containsString:@"displayed"] ||
                [lower containsString:@"currenttime"] || [lower containsString:@"selectframe"] ||
                [lower containsString:@"timestamp"] || [lower containsString:@"pixelbuffer"] ||
                [lower containsString:@"framefortime"]) {
                [matches addObject:[NSString stringWithFormat:@"%@%@ %s", NSStringFromClass(cls), name,
                    method_getTypeEncoding(methods[i]) ?: "-"]];
            }
        }
        free(methods);
    }
    [self note:[NSString stringWithFormat:@"render candidate selectors receiver=%p class=%@ methods=%@",
        receiver, NSStringFromClass(object_getClass(receiver)), matches.count ? [matches.array componentsJoinedByString:@"; "] : @"none"]];
}

- (void)refreshTimelineReceivers {
    YTBoundaryTrace *trace = self.boundaryTrace;
    UIViewController *controller = [self activePlayer];
    if ((!trace.timeline && !trace.sampleHold && !trace.manualComparison && !trace.pictureSamples) || !controller) return;
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    FindReadbackLayers(self.playerView.layer, layers, 0);
    CALayer *layer = layers.count == 1 ? layers.firstObject : nil;
    id renderer = ReadObject(layer, @"sampleBufferRenderer");
    id video = ReadObject(controller, @"activeVideo");
    UIView *host = HostRenderView(self.playerView, layer);
    AVSampleBufferRenderSynchronizer *sync = SynchronizerForReceiver(renderer) ?: SynchronizerForReceiver(layer);
    NSMutableArray *next = [NSMutableArray arrayWithObject:controller];
    if (video) [next addObject:video];
    if (host) [next addObject:host];
    if (sync) [next addObject:sync];
    if (LayerEnqueueHook && layer) [next addObject:layer];
    if (RendererEnqueueHook && renderer) [next addObject:renderer];
    if ([next isEqualToArray:self.boundaryReceivers]) return;
    for (id receiver in self.boundaryReceivers) {
        if (![next containsObject:receiver] && objc_getAssociatedObject(receiver, &BoundaryTraceKey) == trace) {
            objc_setAssociatedObject(receiver, &BoundaryTraceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    for (id receiver in next) objc_setAssociatedObject(receiver, &BoundaryTraceKey, trace, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (id object in @[host ?: NSNull.null, layer ?: NSNull.null, renderer ?: NSNull.null, sync ?: NSNull.null]) {
        if (object != NSNull.null && ![self.boundaryReceivers containsObject:object]) [self noteRenderCandidates:object];
    }
    self.boundaryReceivers = next;
    [self note:[NSString stringWithFormat:@"timeline routes playerView=%p controller=%p:%@ activeVideo=%p:%@ host=%p layer=%p renderer=%p sync=%p",
        self.playerView, controller, NSStringFromClass(controller.class), video,
        video ? NSStringFromClass([video class]) : @"-", host, layer, renderer, sync]];
}

- (void)captureTimeline:(NSUInteger)operation phase:(NSString *)phase {
    if (!self.boundaryTrace.timeline || self.timelineInFlight >= 20) return;
    self.timelineInFlight++;
    __weak typeof(self) weakSelf = self;
    [self captureNumber:[NSString stringWithFormat:@"timeline op=%lu %@", (unsigned long)operation, phase]
        completion:^(__unused NSInteger frame) {
            YTTimeStepPanel *panel = weakSelf;
            if (panel.timelineInFlight) panel.timelineInFlight--;
        }];
}

- (void)sampleTimelineOperation:(NSUInteger)operation entry:(BOOL)entry {
    if (!self.boundaryTrace.timeline) return;
    [self refreshTimelineReceivers];
    self.timelineSampledAt = CACurrentMediaTime();
    [self captureTimeline:operation phase:entry ? @"at-entry" : @"first-observed"];
    NSUInteger run = self.boundaryRun;
    __weak typeof(self) weakSelf = self;
    for (NSNumber *delay in @[@16, @32, @48, @64, @90, @130, @220, @400]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel || panel.boundaryRun != run) return;
            [panel captureTimeline:operation phase:[NSString stringWithFormat:@"+%@ms", delay]];
        });
    }
}

- (void)timelineTick {
    YTBoundaryTrace *trace = self.boundaryTrace;
    if (!trace.timeline) return;
    CFTimeInterval now = CACurrentMediaTime();
    UIViewController *controller = [self activePlayer];
    if (!controller || now >= self.timelineDeadline) {
        [self finishBoundary:controller ? @"观察已完成 · 可导出日志" : @"播放器已切换"];
        [self refresh];
        return;
    }
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    double previous = self.timelineClock;
    CFTimeInterval interval = now - self.timelineTickAt;
    self.timelineClock = clock;
    self.timelineTickAt = now;
    if (isfinite(clock) && isfinite(previous) && fabs(clock - previous) > MAX(0.18, interval * 3) &&
        now - self.timelineSampledAt > 0.16) {
        NSUInteger op = [trace openOperation:[NSString stringWithFormat:@"origin=clock-discontinuity previous=%.7f current=%.7f", previous, clock]];
        if (op) [self sampleTimelineOperation:op entry:NO];
    }
}

- (void)startTimeline {
    if (![self bindBoundaryTraceFor:[self activePlayer] flash:YES marking:NO]) return;
    YTBoundaryTrace *trace = self.boundaryTrace;
    [trace begin:@"timeline setup" label:@"timeline setup"];
    NSUInteger run = ++self.boundaryRun;
    __weak typeof(self) weakSelf = self;
    trace.observePicture = ^(NSUInteger operation) {
        BOOL entry = NSThread.isMainThread;
        void (^sample)(void) = ^{
            YTTimeStepPanel *panel = weakSelf;
            if (panel && panel.boundaryRun == run) [panel sampleTimelineOperation:operation entry:entry];
        };
        if (entry) sample();
        else dispatch_async(dispatch_get_main_queue(), sample);
    };
    trace.timeline = YES;
    [self note:[NSString stringWithFormat:@"timeline start read-only hooks player play/pause/seek=%d/%d/%d video=%d/%d/%d",
        PlayerPlayHook, PlayerPauseHook, PlayerSeekHook, VideoPlayHook, VideoPauseHook, VideoSeekHook]];
    [self note:[NSString stringWithFormat:@"render observation hooks %@", [RenderHooks componentsJoinedByString:@", "]]];
    [self refreshTimelineReceivers];
    self.timelineClock = ReadTime([self activePlayer], @"currentVideoMediaTime");
    self.timelineTickAt = CACurrentMediaTime();
    self.timelineDeadline = self.timelineTickAt + 90;
    self.timelineSampledAt = 0;
    [self captureTimeline:0 phase:@"session baseline"];
    self.timelineTimer = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *timer) {
        YTTimeStepPanel *panel = weakSelf;
        if (panel.window) [panel timelineTick];
        else [timer invalidate];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timelineTimer forMode:NSRunLoopCommonModes];
    self.result.text = @"正在观察 · 操作后点「停止探查」";
    [self refresh];
}

- (void)startManualComparisonHolding:(BOOL)hold flushFirst:(BOOL)flushFirst {
    if (![self hasRange]) {
        self.result.text = @"请先标记当前视频的两个位置";
        return;
    }
    if (![self bindBoundaryTraceFor:[self activePlayer] flash:NO marking:NO manual:YES]) return;
    if (hold && ![self enableSampleHold]) return;
    [self refreshTimelineReceivers];
    self.boundaryTrace.flushFirst = flushFirst;
    self.comparisonBadge = flushFirst ? @"先清队列 · 待跳转" : hold ? @"暂存对照 · 待跳转" : @"原样对照 · 待跳转";
    NSUInteger run = ++self.boundaryRun;
    [self note:[NSString stringWithFormat:@"manual comparison start hold=%d flushFirst=%d start=%.9f end=%.9f OCR=%d",
        hold, flushFirst, [self replayStart], [self replayEnd], self.testNumbers.selected]];
    self.result.text = @"请点跳始、跳终或原生播放 · 完成后停止探查";
    [self refresh];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        [panel finishBoundary:@"手动对照完成 · 可导出日志"];
        [panel refresh];
    });
}

- (void)startPictureTimestampProbe {
    if (![self bindBoundaryTraceFor:[self activePlayer] flash:NO marking:NO manual:YES]) return;
    YTBoundaryTrace *trace = self.boundaryTrace;
    trace.manualComparison = NO;
    YTPictureSamples *samples = [YTPictureSamples new];
    samples.renderer = self.boundaryReceivers.lastObject;
    trace.pictureSamples = samples;
    self.candidatePTS = kCMTimeInvalid;
    self.candidateNumber = -1;
    self.candidateDigest = nil;
    self.candidateBusy = NO;
    NSUInteger run = ++self.boundaryRun;
    [self refreshTimelineReceivers];
    for (id receiver in self.boundaryReceivers) {
        if ([receiver isKindOfClass:AVSampleBufferDisplayLayer.class] ||
            [receiver isKindOfClass:NSClassFromString(@"AVSampleBufferVideoRenderer")]) {
            [self noteRenderCandidates:receiver];
        }
    }
    [self note:[NSString stringWithFormat:@"paused picture PTS probe started OCR=%d", self.testNumbers.selected]];
    self.result.text = @"先播放，再暂停点「读候选」";
    [self refresh];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel.boundaryRun != run) return;
        [panel finishBoundary:@"画面 PTS 探查完成 · 可导出日志"];
        [panel refresh];
    });
}

- (void)inspectVideoDimensions {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking) return;
    NSString *diagnosis = nil;
    double fps = SelectedVideoFPS(controller, &diagnosis);
    NSString *context = nil;
    CVPixelBufferRef picture = CopyTestPicture(self.playerView, &context);
    [self note:[NSString stringWithFormat:@"video dimensions inspection %@ · %@ · %@", self.videoID ?: @"-",
        diagnosis ?: @"selected format unavailable", context ?: @"frame unavailable"]];
    if (!picture) {
        self.result.text = @"画面尚未读到 · 播放后暂停再试";
        return;
    }
    size_t width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture);
    CVPixelBufferRelease(picture);
    self.result.text = isfinite(fps) ?
        [NSString stringWithFormat:@"读回 %zu × %zu · %.3f fps", width, height, fps] :
        [NSString stringWithFormat:@"读回 %zu × %zu · FPS 未确认", width, height];
    [self fitAt:[self panelOrigin]];
}

- (void)togglePictureSeekSource {
    if (![self hasPictureRange] || self.seeking || _looping || self.boundaryTrace) return;
    self.pictureUsesRecordedTime = !self.pictureUsesRecordedTime;
    [self note:[NSString stringWithFormat:@"picture comparison method=%@ fps=%.0f recorded=%.9f/%.9f target=%.9f/%.9f expected=%04ld/%04ld",
        [self usesPicturePosition] ? @"picture-pts" : @"recorded-clock", self.pictureFPS, _firstMark, _lastMark,
        [self replayStart], [self replayEnd], (long)_firstNumber, (long)_lastNumber]];
    self.result.text = self.pictureUsesRecordedTime ? @"按暂停进度跳转 · 可跳始、跳终" : @"按画面时间戳跳转 · 可跳始、跳终";
    [self refresh];
}

- (void)loadSixtyFPSBookmarkPreset {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking || self.markingPicture || _looping || self.boundaryTrace) return;
    double fps = [self readSelectedFPSFor:controller];
    double duration = ReadTime(controller, @"currentVideoTotalMediaTime");
    if (!isfinite(fps) || fabs(fps - 60) > 0.1 || !isfinite(duration) || duration <= 3.1) {
        self.result.text = @"请使用先前的 60 fps 编号视频";
        return;
    }
    self.pictureMarkMode = YES;
    self.pictureFPS = 60;
    self.pictureUsesRecordedTime = YES;
    [self resetBookmarkMetadata];
    _firstNumber = 83;
    _lastNumber = 181;
    _firstMark = 1.385339030;
    _lastMark = 3.019047707;
    [self note:[NSString stringWithFormat:@"picture preset 60fps recordedClock=%.9f/%.9f number=0083/0181 picturePTS=%.9f/%.9f method=recorded-clock",
        _firstMark, _lastMark, _firstNumber / self.pictureFPS, _lastNumber / self.pictureFPS]];
    self.result.text = @"已载入 0083／0181 · 先测暂停进度";
    [self refresh];
}

- (void)configurePictureMarksWithPreset:(BOOL)preset {
    UIViewController *controller = [self activePlayer];
    if (!controller || self.seeking || self.markingPicture || _looping || self.boundaryTrace) return;
    if (self.pictureMarkMode && !preset) {
        self.pictureMarkMode = NO;
        self.result.text = @"已恢复按原标记时间跳转";
        [self note:@"picture bookmarks disabled"];
        [self refresh];
        return;
    }
    double fps = [self readSelectedFPSFor:controller];
    double duration = ReadTime(controller, @"currentVideoTotalMediaTime");
    BOOL thirty = isfinite(fps) && fabs(fps - 30) <= 0.1;
    BOOL sixty = isfinite(fps) && fabs(fps - 60) <= 0.1;
    if (!isfinite(duration) || duration <= 0 || (preset ? (!thirty || fabs(duration - 20) > 0.2) : !(thirty || sixty))) {
        self.result.text = preset ? @"请使用原来的 20 秒、30 fps 编号视频" : @"请使用已知的 30 或 60 fps 编号视频";
        return;
    }
    double mappingFPS = thirty ? 30 : 60;
    if (!preset && isfinite(_firstMark) && (_firstNumber < 0 || self.pictureFPS != mappingFPS || ([self hasRange] && _lastNumber < 0))) {
        self.result.text = @"请先清除现有标签，再标记编号画面";
        return;
    }
    self.pictureMarkMode = YES;
    self.pictureFPS = mappingFPS;
    self.pictureUsesRecordedTime = NO;
    if (preset) {
        [self resetBookmarkMetadata];
        _firstMark = 5.9797735;
        _lastMark = 7.8639689;
        _firstNumber = 179;
        _lastNumber = 236;
        [self note:[NSString stringWithFormat:@"picture preset recordedClock=%.7f/%.7f number=0179/0236 replayPTS=%.9f/%.9f",
            _firstMark, _lastMark, [self replayStart], [self replayEnd]]];
    }
    self.result.text = preset ? @"已载入 0179／0236 · 可跳始、跳终" : @"画面书签已开启 · 暂停后点「记时间」";
    [self note:[NSString stringWithFormat:@"picture bookmarks enabled fps=%.0f", self.pictureFPS]];
    [self refresh];
}

- (void)clearRangeBoundaryObserver {
    _rangePass++;
    if (_rangeBoundaryObserver) [_rangeSynchronizer removeTimeObserver:_rangeBoundaryObserver];
    _rangeBoundaryObserver = nil;
    _rangeSynchronizer = nil;
    [self.loopTimer invalidate];
    self.loopTimer = nil;
}

- (void)clearRangeRateObserver {
    if (_rangeRateObserver) [NSNotificationCenter.defaultCenter removeObserver:_rangeRateObserver];
    _rangeRateObserver = nil;
}

- (void)stopLoop:(NSString *)reason {
    if (!_looping) return;
    _looping = _rangeStarting = _repeatRange = NO;
    self.playingSavedClipID = nil;
    _rangeSession++;
    _sampleInterval = 0;
    [self clearRangeBoundaryObserver];
    [self note:[@"loop stopped: " stringByAppendingString:reason]];
    if (self.seeking) {
        self.seekToken++;
        self.seeking = NO;
    }
}

- (void)resumeRange {
    [self clearRangeBoundaryObserver];
    _rangeStarting = YES;
    double start = _playingRange.start;
    NSUInteger session = _rangeSession;
    __weak typeof(self) weakSelf = self;
    [self seek:start label:_playingRange.usePictureNumbers ? @"picture loop start" : @"loop start" forcePause:YES completion:^(BOOL arrived) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || !panel->_looping || panel->_rangeSession != session) return;
        if (!arrived) {
            [panel stopLoop:@"start unavailable"];
            return;
        }
        if (panel->_playingRange.usePictureNumbers) {
            [panel confirmLoopPicture:session attempts:4];
        } else {
            [panel playFromLoopStart];
        }
    }];
}

- (void)confirmLoopPicture:(NSUInteger)session attempts:(NSUInteger)attempts {
    if (!_looping || session != _rangeSession) return;
    NSInteger expected = _firstNumber;
    __weak typeof(self) weakSelf = self;
    [self captureNumber:[NSString stringWithFormat:@"loop start expected=%04ld", (long)expected] completion:^(NSInteger frame) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || !panel->_looping || panel->_rangeSession != session) return;
        if (frame == expected) {
            [panel playFromLoopStart];
        } else if (attempts > 1 && [panel activePlayer]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 70 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                [weakSelf confirmLoopPicture:session attempts:attempts - 1];
            });
        } else {
            [panel stopLoop:@"start picture not confirmed"];
            panel.result.text = @"未确认到起始画面 · 已停止循环";
            [panel refresh];
        }
    }];
}

- (void)playFromLoopStart {
    [self enterRangePlaybackRequestingPlay:YES];
}

- (void)enterRangePlaybackRequestingPlay:(BOOL)requestPlay {
    UIViewController *controller = [self activePlayer];
    if (!controller || !TypedMethod(controller, @selector(play), 2, 'v', 0)) {
        [self stopLoop:@"play unavailable"];
        return;
    }
    _rangeStarting = NO;
    _loopResumedAt = _loopLastProgressAt = CACurrentMediaTime();
    _loopClock = NAN;
    _rangeClockReadAt = _loopResumedAt;
    [self armRangeBoundaryFor:controller];
    if (requestPlay) [self transport:@"play"];
    else [self refresh];
}

- (AVSampleBufferRenderSynchronizer *)rangeSynchronizer {
    id renderer = self.bookmarkSamples.renderer;
    AVSampleBufferRenderSynchronizer *sync = SynchronizerForReceiver(renderer);
    YTBookmarkScope *scope = objc_getAssociatedObject(self.playerView, &ScopedBookmarkKey);
    if (!sync && renderer && scope.renderer == renderer && ScopeIsCurrent(scope)) sync = scope.sync;
    return sync;
}

- (double)rangeRenderClock:(UIViewController *)controller usingRenderClock:(BOOL *)usingRenderClock {
    AVSampleBufferRenderSynchronizer *sync = [self rangeSynchronizer];
    double time = sync ? CMTimeGetSeconds([sync currentTime]) : NAN;
    *usingRenderClock = isfinite(time);
    return *usingRenderClock ? time : ReadTime(controller, @"currentVideoMediaTime");
}

- (void)armRangeBoundaryFor:(UIViewController *)controller {
    [self clearRangeBoundaryObserver];
    [self clearRangeRateObserver];
    AVSampleBufferRenderSynchronizer *sync = _rangeUsesPictureEnd ? [self rangeSynchronizer] : nil;
    double current = sync ? CMTimeGetSeconds([sync currentTime]) : NAN;
    double end = _playingRange.end;
    __weak typeof(self) weakSelf = self;
    if (sync && isfinite(current) && current < end) {
        _rangePauseAt = end;
        NSUInteger pass = _rangePass;
        __weak AVSampleBufferRenderSynchronizer *weakSync = sync;
        _rangeSynchronizer = sync;
        CMTime boundary = CMTimeMakeWithSeconds(end, 1000000000);
        _rangeBoundaryObserver = [sync addBoundaryTimeObserverForTimes:@[[NSValue valueWithCMTime:boundary]]
            queue:dispatch_get_main_queue() usingBlock:^{
            YTTimeStepPanel *panel = weakSelf;
            AVSampleBufferRenderSynchronizer *activeSync = weakSync;
            if (!panel || !panel->_looping || panel->_rangeStarting || panel->_rangePass != pass) return;
            if (![panel activePlayer] || !activeSync || [panel rangeSynchronizer] != activeSync) {
                [panel stopLoop:@"boundary renderer changed"];
                [panel refresh];
                return;
            }
            double clock = CMTimeGetSeconds([activeSync currentTime]);
            if (!isfinite(clock) || clock < panel->_rangePauseAt - 0.001 || clock > panel->_rangePauseAt + 0.35) {
                [panel stopLoop:@"boundary clock out of range"];
                [panel refresh];
                return;
            }
            [panel finishRangeBoundaryAt:clock usingRenderClock:YES trigger:@"event"];
        }];
        if (_rangeBoundaryObserver) {
            [self note:[NSString stringWithFormat:@"range trigger=event target=%.9f armedClock=%.9f sync=%p", end, current, sync]];
            return;
        }
        _rangeSynchronizer = nil;
    }
    [self note:[NSString stringWithFormat:@"range trigger=poll-fallback target=%.9f basis=%@ renderClock=%.9f progress=%.9f",
        _rangePauseAt, _rangeUsesPictureEnd ? @"render-boundary-unavailable" : @"end-pts-unavailable",
        current, ReadTime(controller, @"currentVideoMediaTime")]];
    self.loopTimer = [NSTimer timerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *timer) {
        YTTimeStepPanel *panel = weakSelf;
        if (panel.window) [panel checkLoop];
        else [timer invalidate];
    }];
    self.loopTimer.tolerance = 0.001;
    [NSRunLoop.mainRunLoop addTimer:self.loopTimer forMode:NSRunLoopCommonModes];
}

- (void)observeRangePauseOn:(AVSampleBufferRenderSynchronizer *)sync session:(NSUInteger)session {
    if (!sync) return;
    [self clearRangeRateObserver];
    __weak typeof(self) weakSelf = self;
    CFTimeInterval requested = CACurrentMediaTime();
    _rangeRateObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVSampleBufferRenderSynchronizerRateDidChangeNotification object:sync queue:nil
        usingBlock:^(NSNotification *notification) {
        AVSampleBufferRenderSynchronizer *notifier = notification.object;
        CMTimebaseRef timebase = notifier.timebase;
        if (!timebase || CMTimebaseGetEffectiveRate(timebase) != 0) return;
        double clock = CMTimeGetSeconds(CMTimebaseGetTime(timebase));
        CFTimeInterval observed = CACurrentMediaTime();
        dispatch_async(dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel || panel->_rangeSession != session || !panel->_rangeRateObserver) return;
            [panel note:[NSString stringWithFormat:@"range pause rate-zero observedAt=%.6f afterMs=%.2f renderClock=%.9f",
                observed, (observed - requested) * 1000, clock]];
            [panel clearRangeRateObserver];
        });
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel->_rangeSession != session || !panel->_rangeRateObserver) return;
        [panel note:@"range pause rate-zero notification not observed"];
        [panel clearRangeRateObserver];
    });
}

- (void)finishRangeBoundaryAt:(double)clock usingRenderClock:(BOOL)renderClock trigger:(NSString *)trigger {
    BOOL repeat = _repeatRange;
    [self note:[NSString stringWithFormat:@"range boundary trigger=%@ repeat=%d final=%.9f pauseAt=%.9f actual=%.9f clock=%@ lateMs=%.2f",
        trigger, repeat, _playingRange.end, _rangePauseAt, clock, renderClock ? @"render" : @"player", (clock - _rangePauseAt)*1000]];
    if (repeat) {
        if (self.testNumbers.selected) [self captureNumber:@"range boundary before loop"];
        [self resumeRange];
        return;
    }
    AVSampleBufferRenderSynchronizer *sync = [self rangeSynchronizer];
    [self stopLoop:@"single pass reached end"];
    NSUInteger session = _rangeSession;
    [self observeRangePauseOn:sync session:session];
    [self transport:@"pause"];
    [self captureNumber:@"range boundary after pause"];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (panel.window && panel->_rangeSession == session && !panel.seeking) {
            [panel captureNumber:@"range boundary settled"];
        }
    });
    self.result.text = @"片段播放结束";
}

- (void)checkLoop {
    if (!_looping || _rangeStarting) return;
    UIViewController *controller = [self activePlayer];
    if (!controller || (_rangeBoundaryObserver && [self rangeSynchronizer] != _rangeSynchronizer)) {
        [self stopLoop:@"player or renderer changed"];
        [self refresh];
        return;
    }
    BOOL usingRenderClock = NO;
    double clock = _rangeUsesPictureEnd ? [self rangeRenderClock:controller usingRenderClock:&usingRenderClock] :
        ReadTime(controller, @"currentVideoMediaTime");
    CFTimeInterval now = CACurrentMediaTime();
    double start = _playingRange.start, end = _playingRange.end;
    double clockDelta = clock - _loopClock;
    BOOL progressJump = isfinite(_loopClock) &&
        (clockDelta < -0.075 || clockDelta > MAX(0.20, (now - _rangeClockReadAt) * 4 + 0.05));
    _rangeClockReadAt = now;
    if (!isfinite(clock) || progressJump || clock < start - 0.10 || clock > end + 0.35) {
        [self stopLoop:@"playback left range or native seek"];
        [self refresh];
        return;
    }
    if (!isfinite(_loopClock) || fabs(clockDelta) >= 0.001) {
        _loopClock = clock;
        _loopLastProgressAt = now;
    }
    if (!_rangeBoundaryObserver && clock >= _rangePauseAt) {
        [self finishRangeBoundaryAt:clock usingRenderClock:usingRenderClock trigger:@"poll-fallback"];
    } else if (now - _loopLastProgressAt >= 1.25 ||
               (now - _loopResumedAt >= 0.25 && (ReadFlag(controller, @"isPlaying") == 0 ||
                   ReadFlag(controller, @"isPaused") == 1 || ReadFlag(controller, @"isPlaybackPaused") == 1))) {
        // A clip whose final frame is at the end of the asset may finish natively.
        [self stopLoop:@"clock stopped"];
        [self refresh];
    }
}

- (void)startRangePlaybackRepeating:(BOOL)repeat {
    if (![self hasRange]) return;
    BOOL useNumbers = [self usesPicturePosition];
    double duration = useNumbers ? 1 / self.pictureFPS : NAN;
    YTPlaybackRange range = {[self replayStart], [self replayEnd], useNumbers ? duration : _firstBookmarkDuration,
        useNumbers ? duration : _lastBookmarkDuration, useNumbers || [self usesBookmarkPTS:YES],
        useNumbers || [self usesBookmarkPTS:NO], useNumbers};
    [self playRange:range savedClipID:nil repeat:repeat];
}

- (void)playRange:(YTPlaybackRange)range savedClipID:(NSString *)identifier repeat:(BOOL)repeat {
    UIViewController *controller = [self activePlayer];
    if (!isfinite(range.start) || !isfinite(range.end) || range.end <= range.start || self.seeking || self.boundaryTrace || !controller ||
        !TypedMethod(controller, @selector(play), 2, 'v', 0) || !TypedMethod(controller, @selector(pause), 2, 'v', 0)) return;
    [self stopLoop:@"manual replay"];
    _playingRange = range;
    self.playingSavedClipID = identifier;
    _rangeSession++;
    _looping = YES;
    _repeatRange = repeat;
    double end = _playingRange.end, duration = NAN;
    NSString *basis = @"progress";
    _rangeUsesPictureEnd = _playingRange.hasEndPTS;
    if (_rangeUsesPictureEnd) {
        duration = _playingRange.endDuration;
        basis = @"sample-duration";
        if (!isfinite(duration) || duration <= 0) {
            double fps = _playingRange.usePictureNumbers ? self.pictureFPS : SelectedVideoFPS(controller, NULL);
            duration = isfinite(fps) && fps > 0 ? 1 / fps : NAN;
            basis = isfinite(duration) ? @"stream-fps" : @"end-pts";
        }
    }
    // Start the pause while the final sample is current, allowing time for polling and pause propagation.
    double offset = isfinite(duration) ? duration * 0.4 : 0;
    _rangePauseAt = end + offset;
    double total = ReadTime(controller, @"currentVideoTotalMediaTime");
    if (isfinite(total) && total > end) _rangePauseAt = MIN(_rangePauseAt, total);
    [self note:[NSString stringWithFormat:@"range start repeat=%d start=%.9f final=%.9f duration=%.9f pauseAt=%.9f basis=%@",
        repeat, _playingRange.start, end, duration, _rangePauseAt, basis]];
    [self resumeRange];
    [self refresh];
}

- (BOOL)playbackIsRunning {
    UIViewController *controller = [self activePlayer];
    if (!controller) return NO;
    CMTimebaseRef timebase = [self rangeSynchronizer].timebase;
    if (timebase) return CMTimebaseGetEffectiveRate(timebase) > 0;
    int playing = ReadFlag(controller, @"isPlaying");
    return playing == 1 || (playing < 0 && ![self pauseBasisFor:controller
        clock:ReadTime(controller, @"currentVideoMediaTime") playing:playing]);
}

- (void)cancelDirectRewind {
    if (!_rewindObserver) return;
    [_rewindSynchronizer removeTimeObserver:_rewindObserver];
    _rewindObserver = nil;
    _rewindSynchronizer = nil;
    self.seekToken++;
    self.seeking = NO;
}

- (void)attachStepAuditFor:(UIViewController *)controller origin:(double)origin target:(double)target {
    YTRewindTrace *probe = _rewindProbe;
    if (!probe) return;
    id video = ReadObject(controller, @"activeVideo");
    YTPictureSamples *panelHistory = self.bookmarkSamples;
    YTBookmarkScope *scope = objc_getAssociatedObject(self.playerView, &ScopedBookmarkKey);
    NSString *prehistory;
    @synchronized (scope) {
        BOOL sameSource = ScopeIsCurrent(scope) && scope.video == video && panelHistory.renderer &&
            scope.renderer == panelHistory.renderer && !scope.awaitingSource;
        YTPictureSamples *history = sameSource ? scope.history : panelHistory;
        prehistory = [NSString stringWithFormat:@"history=%@ renderer=%p %@",
            sameSource ? @"scoped" : history ? @"panel" : @"unavailable",
            panelHistory.renderer, [history submissionsFrom:origin to:target] ?: @""];
    }
    [probe recordEvent:prehistory];
    [self captureNumber:[probe.phase stringByAppendingString:@" before dispatch"]];
    NSMutableArray *receivers = [self.bookmarkReceivers mutableCopy] ?: [NSMutableArray array];
    [receivers addObject:controller];
    if (video) [receivers addObject:video];
    _stepAuditReceivers = [receivers copy];
    for (id receiver in _stepAuditReceivers) {
        objc_setAssociatedObject(receiver, &StepAuditKey, probe, OBJC_ASSOCIATION_RETAIN);
    }
}

- (void)sampleSeekReadback:(CADisplayLink *)link {
    CFTimeInterval started = CACurrentMediaTime();
    UIViewController *controller = [self activePlayer];
    if (!controller || !self.testNumbers.selected || started - _seekReadbackStart > 0.650) {
        [self finishRewindProbe];
        return;
    }

    NSUInteger index = ++_seekReadbackIndex;
    YTRewindTrace *probe = _rewindProbe;
    NSString *phase = probe.phase;
    if (probe.tracePresentation) {
        AVSampleBufferRenderSynchronizer *sync = [self rangeSynchronizer];
        [probe recordEvent:[NSString stringWithFormat:
            @"display callback tick=%lu startedAt=%.6f elapsedMs=%.2f displayTick=%.6f nextDisplayTick=%.6f renderClock=%.9f rate=%.3f",
            (unsigned long)index, started, (started - _seekReadbackStart) * 1000, link.timestamp, link.targetTimestamp,
            sync ? CMTimeGetSeconds([sync currentTime]) : NAN, sync ? sync.rate : NAN]];
    }
    // Bound work across consecutive seeks, including jobs still pending from the last seek.
    if (_readbackConversions >= 3 || _readbackRecognition >= 48) {
        [self note:[NSString stringWithFormat:@"refresh gap %@ tick=%lu elapsedMs=%.2f reason=worker-backlog",
            phase, (unsigned long)index, (started - _seekReadbackStart) * 1000]];
        return;
    }

    NSString *context = nil;
    CVPixelBufferRef picture = CopyTestPicture(self.playerView, &context);
    CFTimeInterval captured = CACurrentMediaTime();
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    double elapsed = (captured - _seekReadbackStart) * 1000;
    NSString *moment = [NSString stringWithFormat:@"%@ refresh tick=%lu elapsedMs=%.2f", phase, (unsigned long)index, elapsed];
    [self note:[NSString stringWithFormat:@"picture source %@ captured=%.6f readMs=%.2f displayTick=%.6f %@",
        moment, captured, (captured - started) * 1000, link.timestamp, context ?: @"" ]];
    if (probe.tracePresentation) {
        [probe recordEvent:[NSString stringWithFormat:
            @"display readback tick=%lu captured=%.6f elapsedMs=%.2f readMs=%.2f pixel=%p playerClock=%.9f",
            (unsigned long)index, captured, elapsed, (captured - started) * 1000, picture, clock]];
    }
    if (!picture) return;

    static dispatch_queue_t conversionQueue, recognitionQueue;
    static CIContext *thumbnailContext;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        conversionQueue = dispatch_queue_create("YTTimeProbe.RefreshConvert", DISPATCH_QUEUE_SERIAL);
        recognitionQueue = dispatch_queue_create("YTTimeProbe.RefreshOCR", DISPATCH_QUEUE_SERIAL);
        thumbnailContext = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
    });
    _readbackConversions++;
    _readbackRecognition++;
    dispatch_group_t group = self.pictureWork;
    dispatch_group_enter(group);
    __weak typeof(self) weakSelf = self;
    dispatch_async(conversionQueue, ^{
        @autoreleasepool {
            CIImage *image = [CIImage imageWithCVPixelBuffer:picture];
            CGFloat width = CGRectGetWidth(image.extent);
            if (width > 640) {
                CGFloat scale = 640 / width;
                image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
            }
            CGImageRef thumbnail = [thumbnailContext createCGImage:image fromRect:CGRectIntegral(image.extent)];
            CVPixelBufferRelease(picture);
            dispatch_async(dispatch_get_main_queue(), ^{
                YTTimeStepPanel *panel = weakSelf;
                if (panel) panel->_readbackConversions--;
            });
            dispatch_async(recognitionQueue, ^{
                @autoreleasepool {
                    NSString *number = thumbnail ? RecognizeTestNumber(
                        [[VNImageRequestHandler alloc] initWithCGImage:thumbnail options:@{}]) : @"thumbnail-unavailable";
                    if (thumbnail) CGImageRelease(thumbnail);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        YTTimeStepPanel *panel = weakSelf;
                        if (panel) {
                            panel->_readbackRecognition--;
                            [panel note:[NSString stringWithFormat:@"readback %@ captured=%.6f clock=%.7f number=%@",
                                moment, captured, clock, number]];
                        }
                        dispatch_group_leave(group);
                    });
                }
            });
        }
    });
}

- (void)finishRewindProbe {
    if (_seekReadbackLink) {
        [_seekReadbackLink invalidate];
        _seekReadbackLink = nil;
        [self note:[NSString stringWithFormat:@"refresh window end %@ ticks=%lu elapsedMs=%.2f",
            _rewindProbe.phase, (unsigned long)_seekReadbackIndex, (CACurrentMediaTime() - _seekReadbackStart) * 1000]];
        dispatch_group_leave(self.pictureWork);
    }
    if (!_rewindProbe) return;
    id renderer = _rewindProbeRenderer;
    if (renderer && objc_getAssociatedObject(renderer, &RewindProbeKey) == _rewindProbe) {
        objc_setAssociatedObject(renderer, &RewindProbeKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
    for (id receiver in _stepAuditReceivers) {
        if (objc_getAssociatedObject(receiver, &StepAuditKey) == _rewindProbe) {
            objc_setAssociatedObject(receiver, &StepAuditKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
    }
    _stepAuditReceivers = nil;
    [_rewindProbe stop];
    NSString *events = [_rewindProbe snapshot];
    [self note:[_rewindProbe targetSummary]];
    if (events.length) [self.log appendFormat:@"-- rewind probe renderer events --\n%@\n-- end rewind probe --\n", events];
    _rewindProbe = nil;
    _rewindProbeRenderer = nil;
}

- (void)startSeekProbeForPhase:(NSString *)phase requestTime:(CFTimeInterval)requestTime
                    targetPTS:(double)targetPTS nativeSeek:(BOOL)native {
    [self finishRewindProbe];
    id renderer = self.bookmarkSamples.renderer;
    if (!self.testNumbers.selected || !renderer) return;
    BOOL step = [phase hasPrefix:@"step probe #"];
    BOOL light = _lightRewindSampling || (native && !step);
    BOOL refresh = _refreshSampling && (step || !native);
    NSString *mode = refresh ? @"refresh" : light ? @"light" : @"dense";
    NSArray<NSNumber *> *delays = light ? (step ? @[@35, @90, @160, @250, @380, @550] : @[@250, @380, @550]) :
        @[@16, @35, @55, @75, @95, @115, @140, @180, @250, @380, @550];
    YTRewindTrace *probe = [[YTRewindTrace alloc] initWithTargetPTS:targetPTS nativeSeek:native];
    _rewindProbe = probe;
    _rewindProbeRenderer = renderer;
    [probe begin:phase label:phase];
    probe.until = requestTime + (refresh ? 0.650 : 0.550);
    probe.tracePresentation = refresh && [phase hasPrefix:@"rewind probe #"];
    objc_setAssociatedObject(renderer, &RewindProbeKey, probe, OBJC_ASSOCIATION_RETAIN);
    [probe recordEvent:[NSString stringWithFormat:@"tapAt=%.6f renderer=%p sampling=%@ targetPTS=%.9f",
        requestTime, renderer, mode, targetPTS]];
    if (refresh) {
        if (probe.tracePresentation) {
            NSMutableArray<CALayer *> *layers = [NSMutableArray array];
            FindReadbackLayers(self.playerView.layer, layers, 0);
            CALayer *layer = layers.count == 1 ? layers.firstObject : nil;
            UIView *host = layer ? HostRenderView(self.playerView, layer) : nil;
            AVSampleBufferRenderSynchronizer *sync = [self rangeSynchronizer];
            NSMutableArray *receivers = [NSMutableArray array];
            if (host) [receivers addObject:host];
            if (sync) [receivers addObject:sync];
            _stepAuditReceivers = [receivers copy];
            for (id receiver in _stepAuditReceivers) {
                objc_setAssociatedObject(receiver, &StepAuditKey, probe, OBJC_ASSOCIATION_RETAIN);
            }
            [probe recordEvent:[NSString stringWithFormat:@"presentation timeline host=%p layer=%p renderer=%p sync=%p",
                host, layer, renderer, sync]];
        }
        _seekReadbackStart = requestTime;
        _seekReadbackIndex = 0;
        dispatch_group_enter(self.pictureWork);
        _seekReadbackLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(sampleSeekReadback:)];
        [_seekReadbackLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_group_t group = self.pictureWork;
    for (NSNumber *delay in delays) {
        dispatch_group_enter(group);
        double remaining = MAX(0, delay.doubleValue / 1000.0 - (CACurrentMediaTime() - requestTime));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTTimeStepPanel *panel = weakSelf;
            if (panel && panel->_rewindProbe == probe) {
                double elapsed = (CACurrentMediaTime() - requestTime) * 1000;
                NSString *moment = [NSString stringWithFormat:@"%@ tap+%@ms sampling=%@ elapsedMs=%.2f",
                    phase, delay, mode, elapsed];
                [panel captureNumber:moment];
                if (delay.intValue == 550) [panel finishRewindProbe];
            }
            dispatch_group_leave(group);
        });
    }
}

- (void)observeNativeSeekFrom:(UIViewController *)controller target:(double)target source:(int)source {
    if (isfinite(_undoMarkClock) && isfinite(target) && fabs(target - _undoMarkClock) >= ArrivalTolerance &&
        [self activePlayer] == controller) [self clearMarkUndo];
    if ((_serialStepToken || _stepAwaitingSettledClock) && [self activePlayer] == controller && isfinite(target) &&
        fabs(target - _serialStepTarget) >= _serialStepTolerance) {
        _settledTarget = _clockAnchor = NAN;
        [self finishSerialStep:@"native-seek" confirmed:NO];
        [self note:@"display step waiting for clock after native seek"];
        [self refresh];
    }
    if (!_observeNativeSeek || !self.testNumbers.selected || self.seeking || self.boundaryTrace ||
        [self activePlayer] != controller || !isfinite(target)) return;
    double before = ReadTime(controller, @"currentVideoMediaTime");
    if (!isfinite(before) || fabs(target - before) < 0.001) return;
    CFTimeInterval entered = CACurrentMediaTime();
    if (fabs(target - _lastNativeSeekTarget) < 0.001 && entered - _lastNativeSeekAt < 0.10) return;
    _lastNativeSeekAt = entered;
    _lastNativeSeekTarget = target;
    NSString *phase = [NSString stringWithFormat:@"native seek probe #%lu", (unsigned long)++_nativeSeekSequence];
    AVSampleBufferRenderSynchronizer *sync = [self rangeSynchronizer];
    [self note:[NSString stringWithFormat:@"%@ entryAt=%.6f from=%.9f requestedTime=%.9f source=%d rate=%.3f",
        phase, entered, before, target, source, sync ? sync.rate : NAN]];
    [self startSeekProbeForPhase:phase requestTime:entered targetPTS:target nativeSeek:YES];
    [_rewindProbe seekSentAt:entered];
}

- (void)rewindWhilePlayingAndPause:(BOOL)pauseAtStart {
    BOOL origin = pauseAtStart && isfinite(_originClock);
    if (!pauseAtStart) {
        [self rewindTo:_playingRange.start sampleDuration:_playingRange.startDuration
            usesPTS:_playingRange.hasStartPTS pauseAtStart:NO];
        return;
    }
    BOOL useNumbers = [self usesPicturePosition];
    double duration = origin ? _originFrameDuration : useNumbers ? 1 / self.pictureFPS : _firstBookmarkDuration;
    BOOL hasPTS = origin ? isfinite(_originPTS) : ([self usesBookmarkPTS:YES] || useNumbers);
    [self rewindTo:origin ? [self originTarget] : [self replayStart] sampleDuration:duration
        usesPTS:hasPTS pauseAtStart:YES];
}

- (void)rewindTo:(double)start sampleDuration:(double)duration usesPTS:(BOOL)hasTargetPTS pauseAtStart:(BOOL)pauseAtStart {
    CFTimeInterval tap = CACurrentMediaTime();
    UIViewController *controller = [self activePlayer];
    SEL seek = NSSelectorFromString(@"seekToTime:");
    BOOL doubleSeek = TypedMethod(controller, seek, 3, 'v', 'd') != NULL;
    BOOL floatSeek = !doubleSeek && TypedMethod(controller, seek, 3, 'v', 'f') != NULL;
    AVSampleBufferRenderSynchronizer *sync = [self rangeSynchronizer];
    double before = sync ? CMTimeGetSeconds([sync currentTime]) : NAN;
    if (!controller || self.seeking || (!doubleSeek && !floatSeek) || !isfinite(start) || !isfinite(before) ||
        (pauseAtStart && !TypedMethod(controller, @selector(pause), 2, 'v', 0))) {
        self.result.text = @"当前播放器无法直接回跳";
        [self note:@"direct rewind unavailable"];
        return;
    }

    if (pauseAtStart) [self stopLoop:@"jump to start"];
    else {
        [self clearRangeBoundaryObserver];
        _rangeStarting = YES;
        _repeatRange = NO;
    }
    [self clearMarkUndo];
    _rangeSession++;
    _settledTarget = _clockAnchor = NAN;
    NSUInteger token = ++self.seekToken;
    self.seeking = YES;
    _rewindSynchronizer = sync;
    __weak typeof(self) weakSelf = self;
    __weak AVSampleBufferRenderSynchronizer *weakSync = sync;
    if (!isfinite(duration) || duration <= 0) {
        double fps = SelectedVideoFPS(controller, NULL);
        duration = isfinite(fps) && fps > 0 ? 1 / fps : 1 / 30.0;
    }

    [self note:[NSString stringWithFormat:@"direct rewind #%lu begin tapAt=%.6f mode=%@ from=%.9f target=%.9f landing=original",
        (unsigned long)token, tap, pauseAtStart ? @"jump-and-pause" : @"replay", before, start]];
    BOOL captureExtraPictures = self.testNumbers.selected && !_lightRewindSampling;
    NSString *phase = [NSString stringWithFormat:@"rewind probe #%lu", (unsigned long)token];
    [self startSeekProbeForPhase:phase requestTime:tap targetPTS:hasTargetPTS ? start : NAN nativeSeek:NO];

    void (^arrived)(CMTime) = ^(CMTime observedTime) {
        YTTimeStepPanel *panel = weakSelf;
        AVSampleBufferRenderSynchronizer *currentSync = weakSync;
        if (!panel || panel.seekToken != token || !panel->_rewindObserver ||
            !currentSync || ![panel activePlayer] || [panel rangeSynchronizer] != currentSync) return;
        double observed = CMTimeGetSeconds(observedTime);
        double actual = CMTimeGetSeconds([currentSync currentTime]);
        if (!isfinite(observed) || !isfinite(actual) || observed < start - 0.002 || observed >= start + duration ||
            actual < start - 0.002 || (!pauseAtStart && actual >= panel->_playingRange.end)) return;
        [panel cancelDirectRewind];
        BOOL running = CMTimebaseGetEffectiveRate(currentSync.timebase) > 0;
        CFTimeInterval arrivedAt = CACurrentMediaTime();
        [panel note:[NSString stringWithFormat:@"direct rewind #%lu arrivedAt=%.6f elapsedMs=%.2f observed=%.9f actual=%.9f relativeToFramePTSUs=%.3f running=%d firstFrameWindow=%d",
            (unsigned long)token, arrivedAt, (arrivedAt - tap) * 1000, observed, actual,
            (actual - start) * 1000000, running, actual < start + duration]];
        if (pauseAtStart) {
            YTRewindTrace *probe = panel->_rewindProbe;
            if (probe.tracePresentation) {
                [probe recordEvent:[NSString stringWithFormat:@"jump pause enter renderClock=%.9f", actual]];
            }
            [panel transport:@"pause"];
            if (probe.tracePresentation) [probe recordEvent:@"jump pause returned"];
            if (captureExtraPictures && panel.testNumbers.selected) {
                NSUInteger settledToken = panel.seekToken;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 320 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    YTTimeStepPanel *ready = weakSelf;
                    if (ready.seekToken == settledToken && !ready.seeking) {
                        [ready captureNumber:@"direct rewind settled after pause"];
                    }
                });
            }
        } else {
            [panel enterRangePlaybackRequestingPlay:!running];
            if (captureExtraPictures && panel.testNumbers.selected) [panel captureNumber:@"direct replay after seek"];
        }
    };
    // A long interval uses the observer's time-jump notification without frequent progress callbacks.
    _rewindObserver = [sync addPeriodicTimeObserverForInterval:CMTimeMake(60, 1)
        queue:dispatch_get_main_queue() usingBlock:arrived];
    if (!_rewindObserver) {
        _rewindSynchronizer = nil;
        self.seeking = NO;
        [self stopLoop:@"direct rewind observer unavailable"];
        self.result.text = @"无法监听回跳";
        [self refresh];
        return;
    }

    if (fabs(before - start) < 0.000001) {
        arrived(CMTimeMakeWithSeconds(start, 1000000000));
        return;
    }
    self.result.text = pauseAtStart ? @"回到首帧后暂停" : @"重播片段中";
    CFTimeInterval sentAt = CACurrentMediaTime();
    [self note:[NSString stringWithFormat:@"direct rewind #%lu seek issued sentAt=%.6f tapToSendMs=%.2f",
        (unsigned long)token, sentAt, (sentAt - tap) * 1000]];
    [_rewindProbe seekSentAt:sentAt];
    BOOL priorPluginSeek = PluginSeekInFlight;
    PluginSeekInFlight = YES;
    if (doubleSeek) ((void (*)(id, SEL, double))objc_msgSend)(controller, seek, start);
    else ((void (*)(id, SEL, float))objc_msgSend)(controller, seek, (float)start);
    PluginSeekInFlight = priorPluginSeek;
    [self refresh];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (panel.seekToken != token || !panel->_rewindObserver) return;
        [panel cancelDirectRewind];
        [panel stopLoop:@"direct rewind unconfirmed"];
        [panel note:[NSString stringWithFormat:@"direct rewind #%lu timed out", (unsigned long)token]];
        panel.result.text = @"未收到首帧回跳确认";
        [panel refresh];
    });
}

- (void)playRangeOnceTapped {
    if (_looping && !self.playingSavedClipID && !_rangeStarting && _sampleInterval <= 0 && [self playbackIsRunning]) {
        [self rewindWhilePlayingAndPause:NO];
    } else {
        [self startRangePlaybackRepeating:NO];
    }
}

- (void)toggleLoop {
    if (_looping) [self pauseVideo];
    else [self startRangePlaybackRepeating:YES];
}

- (void)showSampleAt:(double)position session:(NSUInteger)session {
    if (!_looping || _rangeSession != session || _sampleInterval <= 0) return;
    __weak typeof(self) weakSelf = self;
    [self seek:position label:@"interval sample" forcePause:YES completion:^(BOOL arrived) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || panel->_rangeSession != session) return;
        if (!arrived) {
            [panel stopLoop:@"sample seek failed"];
            return;
        }
        double end = panel->_playingRange.end;
        double next = position < end - 0.000001 ? MIN(position + panel->_sampleInterval, end) : panel->_playingRange.start;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(panel->_sampleHold * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTTimeStepPanel *current = weakSelf;
            if (!current || current->_rangeSession != session || !current.window) return;
            UIViewController *player = [current activePlayer];
            double clock = ReadTime(player, @"currentVideoMediaTime");
            if (!player || !isfinite(clock) || fabs(clock - position) >= ArrivalTolerance ||
                ReadFlag(player, @"isPlaying") == 1) {
                [current stopLoop:@"sample playback interrupted"];
                [current refresh];
                return;
            }
            [current showSampleAt:next session:session];
        });
    }];
}

- (NSArray<NSDictionary *> *)videoClips {
    return [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipKey][self.videoID] ?: @[];
}

- (void)writeVideoClips:(NSArray<NSDictionary *> *)clips updateList:(BOOL)updateList {
    NSUserDefaults *store = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *videos = [[store dictionaryForKey:ClipKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (clips.count) videos[self.videoID] = clips;
    else [videos removeObjectForKey:self.videoID];
    [store setObject:videos forKey:ClipKey];
    [self.launcherControls setNeedsLayout];
    YTRefreshClipShelves();
    if (updateList) [self updateClipPage];
}

- (void)present:(UIAlertController *)alert anchor:(UIView *)anchor {
    CGRect source = CGRectZero;
    alert.popoverPresentationController.sourceView = [self popoverAnchorFor:anchor rect:&source];
    alert.popoverPresentationController.sourceRect = source;
    UIViewController *presenter = self.window.rootViewController;
    while (presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed) {
        presenter = presenter.presentedViewController;
    }
    id<UIViewControllerTransitionCoordinator> transition = presenter.presentedViewController.transitionCoordinator;
    if (presenter.presentedViewController.isBeingDismissed && transition &&
        [transition animateAlongsideTransition:nil completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> context) {
            if (self.window) [self present:alert anchor:anchor];
        }]) return;
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)editClip:(NSDictionary *)record {
    BOOL rename = record != nil;
    double start = _firstMark, end = _lastMark;
    NSData *cover = _firstClipCover;
    double startPTS = [self usesBookmarkPTS:YES] ? _firstBookmarkPTS : NAN;
    double endPTS = [self usesBookmarkPTS:NO] ? _lastBookmarkPTS : NAN;
    double startFrameDuration = isfinite(startPTS) ? _firstBookmarkDuration : NAN;
    double endFrameDuration = isfinite(endPTS) ? _lastBookmarkDuration : NAN;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:rename ? @"重命名片段" : @"保存片段"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"片段名称";
        field.text = record[@"name"];
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"选手名字";
        field.text = record[@"athlete"];
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"标签，用逗号分隔";
        NSArray *tags = [record[@"tags"] isKindOfClass:NSArray.class] ? record[@"tags"] : nil;
        field.text = [tags componentsJoinedByString:@"，"];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        YTTimeStepPanel *panel = weakSelf;
        if (![panel activePlayer]) return;
        NSMutableArray *clips = [[panel videoClips] mutableCopy];
        NSString *name = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *athlete = [weakAlert.textFields[1].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSMutableOrderedSet *tags = [NSMutableOrderedSet orderedSet];
        NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"，,"];
        for (NSString *part in [weakAlert.textFields[2].text componentsSeparatedByCharactersInSet:separators]) {
            NSString *tag = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (tag.length) [tags addObject:tag];
        }
        if (!name.length) name = rename ? record[@"name"] : [NSString stringWithFormat:@"片段 %lu", (unsigned long)clips.count + 1];
        if (rename) {
            NSUInteger index = [clips indexOfObject:record];
            if (index == NSNotFound) return;
            NSMutableDictionary *updated = [record mutableCopy];
            updated[@"name"] = name;
            updated[@"athlete"] = athlete.length ? athlete : nil;
            updated[@"tags"] = tags.array;
            clips[index] = updated;
        } else {
            NSString *identifier = NSUUID.UUID.UUIDString;
            NSMutableDictionary *saved = [@{@"id": identifier, @"name": name, @"start": @(start), @"end": @(end), @"savedAt": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
            saved[@"tags"] = tags.array;
            if (cover.length) saved[@"cover"] = cover;
            if (athlete.length) saved[@"athlete"] = athlete;
            if (isfinite(startPTS)) saved[@"startPTS"] = @(startPTS);
            if (isfinite(endPTS)) saved[@"endPTS"] = @(endPTS);
            if (isfinite(startFrameDuration) && startFrameDuration > 0) saved[@"startFrameDuration"] = @(startFrameDuration);
            if (isfinite(endFrameDuration) && endFrameDuration > 0) saved[@"endFrameDuration"] = @(endFrameDuration);
            [clips addObject:saved];
            [panel note:[NSString stringWithFormat:@"clip timings saved id=%@ startPTS=%.9f endPTS=%.9f startFrameDuration=%.9f endFrameDuration=%.9f",
                identifier, startPTS, endPTS, startFrameDuration, endFrameDuration]];
        }
        if (!rename && panel->_firstMark == start && panel->_lastMark == end) {
            if (panel.edgeBridge) {
                panel->_edgeSavedStart = start;
                panel->_edgeSavedEnd = end;
                panel->_edgeSaveFeedbackPending = YES;
            } else [panel resetClipMarks];
        }
        [panel writeVideoClips:clips updateList:YES];
        if (!rename) {
            UIViewController *player = [panel activePlayer];
            NSMutableDictionary *videoInfo = [ClipInfoAtSave(player,panel.playerView,panel.videoID) mutableCopy];
            if (!videoInfo[@"duration"] && [VideoID(player) isEqualToString:panel.videoID]) {
                double duration = ReadTime(player,@"currentVideoTotalMediaTime");
                if (ClipInfoValidDuration(duration)) videoInfo[@"duration"] = @((NSInteger)llround(duration));
            }
            SaveMatchedClipInfo(panel.videoID,videoInfo);
            [panel note:[NSString stringWithFormat:@"save video metadata title=%d author=%d poster=%d duration=%d",
                videoInfo[@"title"] != nil, videoInfo[@"author"] != nil, videoInfo[@"poster"] != nil, videoInfo[@"duration"] != nil]];
        }
        if (!rename) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                YTTimeStepPanel *current = weakSelf;
                if (!current) return;
                BOOL canShowFeedback = current.window && !current->_closing && !current.compactMode && !current.showingClipPage;
                if (current.edgeBridge) {
                    if (!current->_edgeSaveFeedbackPending ||
                        current->_edgeSavedStart != start || current->_edgeSavedEnd != end) return;
                    if (canShowFeedback && current.edgePanelPresented &&
                        current->_firstMark == start && current->_lastMark == end) {
                        [current.edgeBridge showSuccess:@"save"];
                    }
                    current->_edgeSaveFeedbackPending = NO;
                    [current publishGlassPanel];
                } else if (canShowFeedback) {
                    ShowPanelSaveFeedback(current.save);
                }
            });
        }
        [panel note:[NSString stringWithFormat:@"clip %@ start=%.7f end=%.7f", rename ? @"renamed" : @"saved", start, end]];
        panel.result.text = rename ? @"已重命名片段" : @"片段已保存在本机";
        [panel refresh];
    }]];
    [self present:alert anchor:self.save];
}

- (void)saveClip { if ([self hasRange]) [self editClip:nil]; }

- (BOOL)canOperateOnSavedClip {
    return [self activePlayer] && !self.seeking && !self.boundaryTrace && !_looping &&
        !self.markingPicture && !self.bookmarkJumpActive;
}

- (void)jumpToSavedRange:(YTPlaybackRange)range {
    [self cancelDirectRewind];
    [self stopLoop:@"jump to saved clip"];
    __weak typeof(self) weakSelf = self;
    __weak UIViewController *player = [self activePlayer];
    [self seek:range.start label:@"jump start" forcePause:YES completion:^(BOOL arrived) {
        YTTimeStepPanel *panel = weakSelf;
        if (player && [panel activePlayer] == player) [panel transport:@"pause"];
    }];
}
- (void)goToSavedClip:(NSDictionary *)record {
    if (![self canOperateOnSavedClip]) return;
    YTPlaybackRange range = SavedPlaybackRange(record);
    if (!isfinite(range.start)) return;
    [self note:[NSString stringWithFormat:@"saved clip jump id=%@ time=%.9f", record[@"id"], range.start]];
    __weak typeof(self) weakSelf = self;
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"跳到片段起点？"
        message:record[@"name"] preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"跳始" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if ([weakSelf canOperateOnSavedClip]) [weakSelf jumpToSavedRange:range];
    }]];
    [self present:confirm anchor:self.clipSearchButton];
}

- (void)playSavedClip:(NSDictionary *)record repeat:(BOOL)repeat {
    if (![self canOperateOnSavedClip]) return;
    NSString *identifier = [record[@"id"] isKindOfClass:NSString.class] ? record[@"id"] : @"";
    [self playRange:SavedPlaybackRange(record) savedClipID:identifier repeat:repeat];
}

- (void)stepClip:(NSDictionary *)record direction:(NSInteger)direction {
    UIViewController *controller = [self activePlayer];
    double clock = ReadTime(controller, @"currentVideoMediaTime");
    if (![self canOperateOnSavedClip] || !isfinite(clock) || _stepAwaitingSettledClock || _serialStepWorkerBusy ||
        ![self pauseBasisFor:controller clock:clock playing:ReadFlag(controller, @"isPlaying")]) return;
    YTPlaybackRange range = SavedPlaybackRange(record);
    if (!isfinite(range.start)) return;
    if (clock < range.start - ArrivalTolerance || clock > range.end + ArrivalTolerance) {
        [self jumpToSavedRange:range];
        return;
    }
    if ((direction < 0 && clock <= range.start + ArrivalTolerance) ||
        (direction > 0 && clock >= range.end - ArrivalTolerance)) return;
    [self step:direction minimum:range.start maximum:range.end];
    [self refresh];
}

- (void)confirmDeleteClip:(NSDictionary *)record anchor:(UIButton *)anchor {
    if (![self activePlayer]) return;
    NSString *identifier = record[@"id"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除片段？"
        message:record[@"name"] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak YTPanelButton *deleteControl = (YTPanelButton *)anchor;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
        handler:^(__unused UIAlertAction *action) {
            YTTimeStepPanel *panel = weakSelf;
            if (![panel activePlayer]) return;
            NSMutableArray *clips = [[panel videoClips] mutableCopy];
            NSUInteger index = identifier.length ? [clips indexOfObjectPassingTest:^BOOL(NSDictionary *clip, __unused NSUInteger idx, __unused BOOL *stop) {
                return [identifier isEqual:clip[@"id"]];
            }] : [clips indexOfObject:record];
            if (index == NSNotFound) return;
            [clips removeObjectAtIndex:index];
            YTPanelButton *button = deleteControl;
            BOOL animate = button.window && !UIAccessibilityIsReduceMotionEnabled() &&
                [button.symbolChoices[@"forward"][@"trigger"] isEqual:@"operationCompleted"];
            [panel writeVideoClips:clips updateList:!animate];
            if (animate) {
                UIView *card = button.superview;
                card.userInteractionEnabled = NO;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    RunPanelIconEffect(button.glyph, button.symbolChoices[@"forward"]);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 280 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        [weakSelf updateClipPage];
                    });
                });
            }
            [panel refresh];
        }]];
    [self present:alert anchor:anchor];
}

- (void)updateClipQuery:(NSString *)text {
    NSString *query = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if ([(self.clipQuery ?: @"") isEqualToString:query]) return;
    self.clipQuery = query;
    self.shownClips = nil;
    [self updateClipPage];
}

- (void)clipSearchChanged:(UITextField *)field {
    [self updateClipQuery:field.text];
}

- (void)searchClips:(UIButton *)button {
    if (!self.showingClipPage) return;
    NSString *previous = self.clipQuery;
    if (previous.length) { [self updateClipQuery:nil]; return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"搜索片段名";
        field.text = previous;
        field.returnKeyType = UIReturnKeySearch;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        [field addTarget:self action:@selector(clipSearchChanged:) forControlEvents:UIControlEventEditingChanged];
    }];
    __weak typeof(self) weakSelf = self;
    __weak UITextField *field = alert.textFields.firstObject;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *action) {
        [weakSelf updateClipQuery:previous];
    }]];
    if (previous.length) [alert addAction:[UIAlertAction actionWithTitle:@"清除" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        [weakSelf updateClipQuery:nil];
    }]];
    UIAlertAction *apply = [UIAlertAction actionWithTitle:@"搜索" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        if (field) [weakSelf updateClipQuery:field.text];
    }];
    [alert addAction:apply];
    alert.preferredAction = apply;
    [self present:alert anchor:button];
}

- (void)closeClipSwipesOnScroll:(UIPanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    for (UIView *row in self.clipRows.arrangedSubviews) {
        if ([row isKindOfClass:YTClipSwipeRow.class]) [(YTClipSwipeRow *)row closeSwipe];
    }
}
- (void)removeNativeClipList {
    UIViewController *host = self.nativeClipHost;
    self.nativeClipHost = nil;
    self.nativeClipScroll = nil;
    if (!host) return;
    [host willMoveToParentViewController:nil];
    [host.viewIfLoaded removeFromSuperview];
    [host removeFromParentViewController];
    self.clipScroll.hidden = NO;
}

- (void)installNativeClipListForRows:(NSArray<UIView *> *)rows records:(NSArray<NSDictionary *> *)records
                             offset:(CGFloat)offset {
    if (!rows.count) return;
    Class factory = NSClassFromString(@"YTNativeLibraryPreview");
    SEL selector = @selector(makeFloatingClipListWithRows:indices:top:bottom:stride:deleted:renamed:scrollReady:);
    UIViewController *parent = objc_getAssociatedObject(self.window, &PanelControllerKey);
    if (parent.viewIfLoaded != self || ![factory respondsToSelector:selector]) {
        [self note:parent.viewIfLoaded != self ? @"clip list fallback: panel controller unavailable" : @"clip list fallback: SwiftUI factory unavailable"];
        return;
    }
    CGRect cover = LayerFrame(PanelItem(@"clips",@"封面占位"));
    CGFloat height = CGRectGetHeight(cover);
    CGFloat width = PanelPageSize(@"clips").width;
    if (width < 1 || height < 1) return;
    NSMutableArray<NSNumber *> *indices = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSUInteger i = 0; i < rows.count; i++) [indices addObject:@(i)];
    NSDictionary *page = PanelPage(@"clips");
    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakHost = nil;
    @try {
        UIViewController *host = [factory makeFloatingClipListWithRows:rows indices:indices top:CGRectGetMinY(cover)
            bottom:[page[@"clipCoverBottom"] doubleValue] stride:height + [page[@"clipCoverGap"] doubleValue]
            deleted:^(NSNumber *index) {
                NSUInteger i = index.unsignedIntegerValue;
                if (i < records.count) [weakSelf confirmDeleteClip:records[i] anchor:weakSelf.clipSearchButton];
            } renamed:^(NSNumber *index) {
                NSUInteger i = index.unsignedIntegerValue;
                if (i < records.count) [weakSelf editClip:records[i]];
            } scrollReady:^(UIScrollView *scroll) {
                if (!weakSelf.showingClipPage || ![scroll isDescendantOfView:weakSelf.clipPage]) return;
                weakSelf.nativeClipScroll = scroll;
                CGFloat top = -scroll.adjustedContentInset.top;
                CGFloat bottom = MAX(top,scroll.contentSize.height-scroll.bounds.size.height+scroll.adjustedContentInset.bottom);
                [scroll setContentOffset:CGPointMake(0,MAX(top,MIN(bottom,offset))) animated:NO];
            }];
        if (!host) { [self note:@"clip list fallback: SwiftUI factory returned no host"]; return; }
        weakHost = host;
        [parent addChildViewController:host];
        host.view.frame = self.clipPage.bounds;
        host.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.clipPage insertSubview:host.view aboveSubview:self.clipScroll];
        self.nativeClipHost = host;
        [host didMoveToParentViewController:parent];
        self.clipScroll.hidden = YES;
        [self note:@"clip list renderer=SwiftUI swipeActions"];
    } @catch (NSException *exception) {
        UIViewController *failed = weakHost;
        [failed willMoveToParentViewController:nil];
        [failed.viewIfLoaded removeFromSuperview];
        [failed removeFromParentViewController];
        self.nativeClipHost = nil;
        self.clipScroll.hidden = NO;
        [self note:[NSString stringWithFormat:@"native clip list unavailable: %@ (%@)",exception.name,exception.reason]];
    }
}
- (void)updateClipPage {
    NSArray<NSDictionary *> *records = [self videoClips];
    self.clipListLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)records.count];
    if (self.clipQuery.length) {
        NSString *query = self.clipQuery;
        records = [records filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *record, __unused NSDictionary *bindings) {
            return [record[@"name"] isKindOfClass:NSString.class] && [record[@"name"] localizedCaseInsensitiveContainsString:query];
        }]];
    }
    SetPanelButtonState(self.clipSearchButton,self.clipQuery.length > 0,self.clipQuery.length ? @"退出搜索" : @"搜索片段");
    self.clipPageTitle.text = [NSString stringWithFormat:@"%lu", (unsigned long)records.count];
    if (!self.showingClipPage || [records isEqualToArray:self.shownClips]) return;
    if (self.glassHost) {
        [self loadGlassClipRecords:records];
        [self refresh];
        return;
    }
    BOOL firstListDisplay = self.shownClips == nil;
    CGFloat nativeOffset = self.nativeClipScroll.contentOffset.y;
    [self removeNativeClipList];
    NSMutableArray<UIView *> *nativeRows = [NSMutableArray array];
    self.shownClips = records;
    for (UIView *view in [self.clipRows.arrangedSubviews copy]) [view removeFromSuperview];
    self.clipActions = [NSMutableArray array];
    self.clipStepActions = [NSMutableArray array];
    self.clipTransportActions = [NSMutableArray array];
    self.clipRepeatActions = [NSMutableDictionary dictionary];
    self.clipManagementActions = [NSMutableArray array];

    if (!records.count) {
        UILabel *empty = [UILabel new];
        empty.text = self.clipQuery.length ? @"未找到匹配的片段" : @"还没有保存的片段";
        empty.textColor = UIColor.lightGrayColor;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.font = [UIFont systemFontOfSize:12];
        [empty.heightAnchor constraintEqualToConstant:28].active = YES;
        [self.clipRows addArrangedSubview:empty];
    }

    __weak typeof(self) weakSelf = self;
    NSDictionary *coverItem = PanelItem(@"clips", @"封面占位");
    CGRect coverFrame = LayerFrame(coverItem);
    CGFloat coverTop = CGRectGetMinY(coverFrame);
    for (NSDictionary *record in records) {
        NSData *cover = [record[@"cover"] isKindOfClass:NSData.class] ? record[@"cover"] : nil;
        UIImage *image = cover.length ? [UIImage imageWithData:cover] : nil;
        UIImageView *thumbnail = [[UIImageView alloc] initWithImage:image ?: [UIImage systemImageNamed:@"film"]];
        thumbnail.tintColor = UIColor.lightGrayColor;
        thumbnail.backgroundColor = [HexColor(coverItem[@"color"]) colorWithAlphaComponent:[coverItem[@"opacity"] doubleValue]];
        thumbnail.layer.cornerRadius = [coverItem[@"radius"] doubleValue];
        thumbnail.clipsToBounds = YES;
        thumbnail.contentMode = image ? UIViewContentModeScaleAspectFit : UIViewContentModeCenter;
        UIView *coverView = [UIView new];
        UIView *card = [UIView new];
        [card.heightAnchor constraintEqualToConstant:coverFrame.size.height].active = YES;
        PlaceLayoutView(card, coverView, CGRectOffset(coverFrame, 0, -coverTop));
        thumbnail.frame = coverView.bounds;
        [coverView addSubview:thumbnail];
        UIButton *jump = [UIButton buttonWithType:UIButtonTypeCustom];
        jump.accessibilityLabel = @"跳到片段开头";
        jump.frame = coverView.bounds;
        [coverView addSubview:jump];

        UIButton *rename = ClipSwipeButton(@"pencil",@"重命名片段",UIColor.systemOrangeColor);
        UIButton *delete = ClipSwipeButton(@"trash.fill",@"删除片段",UIColor.systemRedColor);

        double seconds = ReadClipNumber(record, @"startPTS", NO);
        if (!isfinite(seconds)) seconds = ReadClipNumber(record, @"start", NO);
        long long wholeSeconds = isfinite(seconds) && seconds < 0x1p62 ? (long long)seconds : 0;
        NSString *time = wholeSeconds >= 3600 ?
            [NSString stringWithFormat:@"%lld:%02lld:%02lld", wholeSeconds / 3600, (wholeSeconds / 60) % 60, wholeSeconds % 60] :
            [NSString stringWithFormat:@"%lld:%02lld", wholeSeconds / 60, wholeSeconds % 60];

        NSDictionary *titleItem = PanelItem(@"clips", @"片段名");
        CGRect titleFrame = CGRectOffset(LayerFrame(titleItem), -coverFrame.origin.x, -coverTop);
        NSString *name = Text(record[@"name"], @"");
        UIView *nameBadge = nil;
        if (name.length) {
            nameBadge = ClipTextBadge(name,titleFrame,coverFrame.size.width-CGRectGetMinX(titleFrame),titleItem,2,NO);
            [coverView addSubview:nameBadge];
        }
        NSString *athlete = Text(record[@"athlete"], @"");
        if (athlete.length) {
            NSDictionary *athleteItem = PanelItem(@"clips", @"运动员名字");
            CGRect athleteFrame = CGRectOffset(LayerFrame(athleteItem), -coverFrame.origin.x, -coverTop);
            CGFloat gap = MAX(0,CGRectGetMinY(athleteFrame)-CGRectGetMaxY(titleFrame));
            athleteFrame.origin.y = nameBadge ? CGRectGetMaxY(nameBadge.frame)+gap : CGRectGetMinX(athleteFrame);
            [coverView addSubview:ClipTextBadge(athlete,athleteFrame,coverFrame.size.width-CGRectGetMinX(athleteFrame),athleteItem,1,NO)];
        }
        NSDictionary *timeItem = PanelItem(@"clips", @"开始时间");
        CGRect timeFrame = CGRectOffset(LayerFrame(timeItem), -coverFrame.origin.x, -coverTop);
        NSString *reference = Text(timeItem[@"text"],@"0:23");
        CGFloat padding = [timeItem[@"badge"][@"padding"] doubleValue];
        UIFont *font = [UIFont systemFontOfSize:[timeItem[@"pointSize"] doubleValue] weight:TextWeight(timeItem[@"weight"])];
        CGFloat anchor = CGRectGetMinX(timeFrame) + ceil([reference sizeWithAttributes:@{NSFontAttributeName:font}].width) + 2*padding;
        [coverView addSubview:ClipTextBadge(time,timeFrame,MIN(coverFrame.size.width-2,anchor),timeItem,1,YES)];
        UIButton *back = LayoutButton(@"backward.fill", @"在片段内后退一步", nil, NULL);
        PlaceConfiguredButton(card, back, @"clips", @"后退", -coverTop);
        UIButton *transport = LayoutButton(@"play.fill", @"播放", self, @selector(toggleTransport));
        PlaceConfiguredButton(card, transport, @"clips", @"播放／暂停", -coverTop);
        BOOL running = ((YTPanelButton *)self.transportButton).showingActive;
        SetPanelButtonState(transport, running, running ? @"暂停" : @"播放");
        UIButton *forward = LayoutButton(@"forward.fill", @"在片段内前进一步", nil, NULL);
        PlaceConfiguredButton(card, forward, @"clips", @"前进", -coverTop);
        UIButton *play = LayoutButton(@"play.rectangle.fill", @"播放片段", nil, NULL);
        PlaceConfiguredButton(card, play, @"clips", @"播放片段", -coverTop);
        UIButton *repeat = LayoutButton(@"repeat", @"循环播放片段", nil, NULL);
        PlaceConfiguredButton(card, repeat, @"clips", @"循环", -coverTop);
        NSString *identifier = [record[@"id"] isKindOfClass:NSString.class] ? record[@"id"] : nil;
        ((YTPanelButton *)play).clipID = identifier;
        if (identifier.length) self.clipRepeatActions[identifier] = repeat;
        else [self.clipActions addObject:repeat];
        [jump addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSelf goToSavedClip:record];
        }] forControlEvents:UIControlEventTouchUpInside];
        [play addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSelf playSavedClip:record repeat:NO];
        }] forControlEvents:UIControlEventTouchUpInside];
        [repeat addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            YTTimeStepPanel *panel = weakSelf;
            if (!panel) return;
            if (panel->_looping && panel->_repeatRange && identifier.length && [identifier isEqualToString:panel.playingSavedClipID]) {
                [panel toggleLoop];
            } else {
                [panel playSavedClip:record repeat:YES];
            }
        }] forControlEvents:UIControlEventTouchUpInside];
        [back addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSelf stepClip:record direction:-1];
        }] forControlEvents:UIControlEventTouchUpInside];
        [forward addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSelf stepClip:record direction:1];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rename addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSelf editClip:record];
        }] forControlEvents:UIControlEventTouchUpInside];
        __weak UIButton *deleteButton = delete;
        [delete addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSelf confirmDeleteClip:record anchor:deleteButton];
        }] forControlEvents:UIControlEventTouchUpInside];

        [self.clipActions addObjectsFromArray:@[jump, play]];
        [self.clipStepActions addObjectsFromArray:@[back, forward]];
        [self.clipTransportActions addObject:transport];
        [self.clipManagementActions addObjectsFromArray:@[rename, delete]];
        YTClipSwipeRow *row = [YTClipSwipeRow new];
        row.content = card;
        row.actions = @[rename,delete];
        [row.heightAnchor constraintEqualToConstant:coverFrame.size.height].active = YES;
        card.frame = CGRectMake(0,0,PanelPageSize(@"clips").width,coverFrame.size.height);
        CGFloat right = CGRectGetMaxX(coverFrame), centerY = (coverFrame.size.height-38)/2;
        rename.frame = CGRectMake(right-88,centerY,38,38);
        delete.frame = CGRectMake(right-44,centerY,38,38);
        [row addSubview:rename];
        [row addSubview:delete];
        [row addSubview:card];
        [self.clipRows addArrangedSubview:row];
        [nativeRows addObject:card];
    }
    [self installNativeClipListForRows:nativeRows records:records offset:firstListDisplay ? 0 : nativeOffset];
    if (!self.nativeClipHost) {
        for (NSUInteger i = 0; i < nativeRows.count; i++) {
            YTClipSwipeRow *original = (id)self.clipRows.arrangedSubviews[i];
            if (nativeRows[i].superview != original) [original addSubview:nativeRows[i]];
            [original installSwipe];
        }
    }
    [self fitAt:[self panelOrigin]];
    if (firstListDisplay) {
        [self layoutIfNeeded];
        [self.clipScroll layoutIfNeeded];
        [self.clipScroll setContentOffset:CGPointMake(0, -self.clipScroll.contentInset.top) animated:NO];
    }
    [self refresh];
}

- (void)setClipPageVisible:(BOOL)visible {
    [self showPanelModeCompact:NO clips:visible];
}

- (void)showClips { [self setClipPageVisible:YES]; }
- (void)hideClips { [self setClipPageVisible:NO]; }
- (void)dismissClipList {
    if (self.edgeBridge) [self hideClips];
    else [self close];
}

- (void)exportLog {
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"导出日志" message:nil preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [menu addAction:[UIAlertAction actionWithTitle:@"播放键探查" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            [weakSelf shareLogText:NativeTransportReport() prefix:@"YTNativeTransportProbe"];
        });
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"面板日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf exportPanelLog];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self present:menu anchor:self];
}
- (void)exportPanelLog {
    if (self.boundaryTrace) {
        self.result.text = @"请等探查完成，或先点「停止探查」";
        return;
    }
    [self refresh];
    __weak typeof(self) weakSelf = self;
    dispatch_group_notify(self.pictureWork, dispatch_get_main_queue(), ^{
        YTTimeStepPanel *panel = weakSelf;
        if (panel.window) [panel shareLog];
    });
}

- (void)shareLog {
    [self shareLogText:self.log prefix:@"YTFrameStep"];
}

static BOOL ShareFrameStepLog(NSString *report, NSString *prefix, UIView *anchor) {
    UIViewController *presenter = anchor.window.rootViewController;
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    if (!presenter.viewIfLoaded.window || presenter.isBeingDismissed) return NO;
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.txt",prefix,NSUUID.UUID.UUIDString]]];
    if (![report writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return NO;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = anchor;
    share.popoverPresentationController.sourceRect = anchor.bounds;
    share.completionWithItemsHandler = ^(__unused UIActivityType type, __unused BOOL done, __unused NSArray *items, __unused NSError *error) {
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
    };
    [presenter presentViewController:share animated:YES completion:nil];
    return YES;
}

- (void)shareLogText:(NSString *)report prefix:(NSString *)prefix {
    if (!ShareFrameStepLog(report, prefix, self)) self.result.text = @"导出日志失败";
}

- (void)close {
    if (_closing) return;
    [self removeNativeClipList];
    _closing = YES;
    self.userInteractionEnabled = NO;
    if (self.window && !self.edgeBridge) [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint([self panelOrigin]) forKey:PanelOriginKey];
    [_idleTimer invalidate];
    _idleTimer = nil;
    [self finishSerialStep:@"panel-closed" confirmed:NO];
    [self finishRewindProbe];
    [self cancelDirectRewind];
    [self finishBoundary:@"面板关闭"];
    [self disconnectBookmarkSamples];
    if (_looping) [self pauseVideo];
    [self clearRangeRateObserver];
    [self.timer invalidate];
    self.timer = nil;
    LastFrameStepPanelLog = [self.log copy];
    UIViewAnimationOptions options = UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:0.20 delay:0 options:options animations:^{
        if (!self.glassHost && !self.edgeHost && !UIAccessibilityIsReduceMotionEnabled()) self.transform = CGAffineTransformMakeScale(0.94, 0.94);
        self.alpha = 0;
    } completion:^(__unused BOOL finished) {
        UIWindow *window = self.window;
        UIViewController *panelController = objc_getAssociatedObject(window, &PanelControllerKey);
        [panelController beginAppearanceTransition:NO animated:NO];
        [self removeFromSuperview];
        [panelController endAppearanceTransition];
        [self.glassHost willMoveToParentViewController:nil];
        [self.glassHost.viewIfLoaded removeFromSuperview];
        [self.glassHost removeFromParentViewController];
        self.glassHost = nil;
        self.glassBridge = nil;
        [self.edgeHost willMoveToParentViewController:nil];
        [self.edgeHost.viewIfLoaded removeFromSuperview];
        [self.edgeHost removeFromParentViewController];
        self.edgeHost = nil;
        self.edgeBridge = nil;
        if (VisibleTimePanel == self) VisibleTimePanel = nil;
        if (window && objc_getAssociatedObject(window, &PanelKey) == self) {
            objc_setAssociatedObject(window, &PanelKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(window, &PanelControllerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }];
}

- (void)dealloc {
    [_idleTimer invalidate];
    [self finishRewindProbe];
    [self cancelDirectRewind];
    [self disconnectBookmarkSamples];
    [self.timer invalidate];
    [self clearRangeBoundaryObserver];
    [self clearRangeRateObserver];
}
@end

@interface YTTimeStepLauncher : NSObject
@end

@implementation YTTimeStepLauncher
- (void)keepControlsVisible:(UIButton *)button {
    Class overlayController = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    SEL reset = NSSelectorFromString(@"resetAutoHideTimer");
    for (UIResponder *node = button.nextResponder; node; node = node.nextResponder) {
        if ([node isKindOfClass:overlayController] && TypedMethod(node, reset, 2, 'v', 0)) {
            ((void (*)(id, SEL))objc_msgSend)(node, reset);
            return;
        }
    }
}

- (YTTimeStepPanel *)openPanelFor:(UIButton *)sender {
    UIWindow *window = sender.window;
    if (!window) return nil;
    UIView *view = PlayerView(sender.superview);
    UIViewController *controller = PlayerController(view);
    NSString *videoID = VideoID(controller);
    if (!videoID || IsLive(controller) || PanelPlayerIsFloating(view, controller)) return nil;
    YTTimeStepPanel *open = objc_getAssociatedObject(window, &PanelKey);
    if (open) {
        if ([open.videoID isEqualToString:videoID]) {
            open.launcherControls = sender.superview.superview;
            [open considerPlayer:view inWindow:window];
            return open;
        }
        [open close];
        return nil;
    }
    YTTimeStepPanel *panel = [[YTTimeStepPanel alloc] initWithPlayerView:view controller:controller videoID:videoID];
    panel.launcherControls = sender.superview.superview;
    UIViewController *panelController = [UIViewController new];
    panelController.view = panel;
    objc_setAssociatedObject(window, &PanelControllerKey, panelController, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [panelController beginAppearanceTransition:YES animated:NO];
    [window addSubview:panel];
    [panelController endAppearanceTransition];
    objc_setAssociatedObject(window, &PanelKey, panel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    VisibleTimePanel = panel;
    [panel installGlassPanelIn:panelController];
    [panel installEdgePanelIn:panelController];
    [panel startNear:[sender convertRect:sender.bounds toView:window]];
    return panel;
}

- (void)toggle:(UIButton *)sender {
    if (!sender.window) return;
    YTTimeStepPanel *previous = objc_getAssociatedObject(sender.window, &PanelKey);
    YTTimeStepPanel *panel = [self openPanelFor:sender];
    if (panel && panel == previous) {
        if (!panel.edgeBridge) [panel close];
        else if (panel.showingClipPage) {
            panel.edgePanelPresented = YES;
            [panel hideClips];
        } else [panel toggleEdgePanel];
    }
}

- (void)clips:(UIButton *)sender {
    UIViewController *controller = PlayerController(PlayerView(sender.superview));
    NSString *videoID = VideoID(controller);
    if (!videoID.length) return;
    id savedClips = [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipKey][videoID];
    if (![savedClips isKindOfClass:NSArray.class] || [savedClips count] == 0) return;
    YTTimeStepPanel *existing = objc_getAssociatedObject(sender.window, &PanelKey);
    YTTimeStepPanel *panel = [self openPanelFor:sender];
    if (!panel) return;
    if (panel.showingClipPage) [panel hideClips];
    else {
        if (panel.edgeBridge && panel != existing) {
            panel.edgePanelPresented = NO;
            [panel setNeedsLayout];
        }
        [panel showClips];
    }
}

- (void)diagnostics:(UIButton *)sender {
    if (!sender.window) return;
    YTTimeStepPanel *panel = objc_getAssociatedObject(sender.window, &PanelKey);
    NSString *panelLog = panel.log.length ? [panel.log copy] : LastFrameStepPanelLog ?: @"尚无面板记录";
    NSString *combined = [NSString stringWithFormat:@"YTFrameStep 0.3.35\n\n面板记录\n%@\n\n播放器事件\n%@",
        panelLog, NativeTransportReport()];
    ShareFrameStepLog(combined, @"YTFrameStep-Diagnostics", sender);
}

- (void)options:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    UIButton *sender = (id)press.view;
    YTTimeStepPanel *panel = [self openPanelFor:sender];
    if (!panel.edgeBridge) return;
    [panel exportLog];
}
@end

static BOOL ControlsShown(UIView *controls) {
    for (UIView *view = controls; view; view = view.superview) {
        if (view.hidden) return NO;
        NSNumber *shown = objc_getAssociatedObject(view, &VisibilityKey);
        if (shown) return shown.boolValue;
    }
    return YES;
}

static void ShowLauncher(UIView *host, BOOL visible) {
    if (!host) return;
    host.userInteractionEnabled = visible;
    host.accessibilityElementsHidden = !visible;
    CGFloat alpha = visible ? 1 : 0;
    if (host.alpha == alpha) return;
    NSTimeInterval duration = UIView.inheritedAnimationDuration;
    if (duration <= 0 || duration > 1) duration = 0.20;
    [UIView animateWithDuration:duration delay:0
        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseInOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{ host.alpha = alpha; } completion:nil];
}

static UIView *MirrorControl(UIView *controls) {
    for (UIView *child in controls.subviews) {
        if ([child.accessibilityIdentifier isEqualToString:@"YTMirror.PlayerButton"]) return child;
        for (UIView *nested in child.subviews) {
            if ([nested.accessibilityIdentifier isEqualToString:@"YTMirror.PlayerButton"]) return nested;
        }
    }
    return nil;
}

static char LauncherSymbolKey, LauncherConfigurationKey;
static const CGFloat LauncherSymbolPointSize = 21;

static void SetLauncherIcon(UIButton *button, NSString *symbolName, UIImageSymbolConfiguration *configuration) {
    UIImage *icon = [UIImage systemImageNamed:symbolName withConfiguration:configuration];
    [button setPreferredSymbolConfiguration:configuration forImageInState:UIControlStateNormal];
    [button setImage:[icon imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal]
            forState:UIControlStateNormal];
    [button setImage:[icon imageWithTintColor:[UIColor colorWithWhite:0.55 alpha:1]
        renderingMode:UIImageRenderingModeAlwaysOriginal] forState:UIControlStateDisabled];
}

static UIButton *LauncherButton(YTTimeStepLauncher *target, NSString *symbol, NSString *label,
                                NSString *identifier, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    objc_setAssociatedObject(button, &LauncherSymbolKey, symbol, OBJC_ASSOCIATION_COPY_NONATOMIC);
    button.accessibilityIdentifier = identifier;
    button.accessibilityLabel = label;
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [button addTarget:target action:@selector(keepControlsVisible:) forControlEvents:UIControlEventTouchDown];
    return button;
}

static void LayoutLauncher(UIView *controls) {
    UIView *host = objc_getAssociatedObject(controls, &LauncherHostKey);
    UIView *player = PlayerView(controls);
    UIWindow *window = controls.window;
    if (window && player) {
        YTTimeStepPanel *panel = objc_getAssociatedObject(window, &PanelKey) ?: VisibleTimePanel;
        if (panel) [panel considerPlayer:player inWindow:window];
    }
    UIViewController *controller = PlayerController(player);
    if (!window || !player || IsLive(controller) || PanelPlayerIsFloating(player, controller) || CGRectGetHeight(controls.bounds) < 126) {
        host.hidden = YES;
        return;
    }
    AttachNativeTransportProbe(controls,controller);
    CGRect safe = UIEdgeInsetsInsetRect(controls.bounds, controls.safeAreaInsets);
    UIView *mirror = MirrorControl(controls);
    UIButton *mirrorButton = [mirror isKindOfClass:UIButton.class] ? (UIButton *)mirror : nil;
    if (!mirrorButton) {
        for (UIView *child in mirror.subviews) {
            if ([child isKindOfClass:UIButton.class]) { mirrorButton = (UIButton *)child; break; }
        }
    }
    UIImageSymbolConfiguration *configuration =
        [mirrorButton preferredSymbolConfigurationForImageInState:UIControlStateNormal] ?:
        mirrorButton.currentImage.symbolConfiguration ?:
        [UIImageSymbolConfiguration configurationWithPointSize:LauncherSymbolPointSize weight:UIImageSymbolWeightMedium];
    UIFont *fpsFont = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    BOOL visible = ControlsShown(controls);
    double fps = visible ? SelectedVideoFPS(controller, NULL) : NAN;
    NSString *fpsText = isfinite(fps) && fps > 0 ? [NSString stringWithFormat:@"%.2f fps", fps] : @"— fps";
    CGFloat fpsWidth = ceil([@"000.00 fps" sizeWithAttributes:@{NSFontAttributeName:fpsFont}].width) + 4;
    CGRect slot = mirror ? [mirror convertRect:mirror.bounds toView:controls] :
        CGRectMake(CGRectGetMinX(safe) + 6, CGRectGetMinY(safe) + 48, 44, 44);
    BOOL edgeControls = NO;
    if (@available(iOS 26.0, *)) edgeControls = NSClassFromString(@"YTEdgePanelBridge") != Nil;
    NSString *videoID = edgeControls ? VideoID(controller) : nil;
    id savedClips = videoID.length ? [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipKey][videoID] : nil;
    BOOL hasClips = [savedClips isKindOfClass:NSArray.class] && [savedClips count] > 0;
    CGFloat clipsX = 44 + fpsWidth;
    CGFloat logsX = clipsX + (hasClips ? 44 : 0);
    CGFloat width = edgeControls ? logsX + 44 : clipsX;
    CGRect frame = CGRectMake(CGRectGetMaxX(slot), CGRectGetMidY(slot) - 22, width, 44);
    if (!host) {
        static YTTimeStepLauncher *target;
        if (!target) target = [YTTimeStepLauncher new];
        host = [[UIView alloc] initWithFrame:frame];
        host.hidden = YES;
        host.alpha = visible ? 1 : 0;
        host.userInteractionEnabled = visible;
        host.accessibilityElementsHidden = !visible;
        UIButton *clock = LauncherButton(target, @"clock", @"时间步进", @"YTTimeProbe.TimeStep", @selector(toggle:));
        clock.frame = CGRectMake(0, 0, 44, 44);
        if (edgeControls)
            [clock addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:target action:@selector(options:)]];
        [host addSubview:clock];
        NSString *clipSymbol = @"inset.filled.tophalf.bottomhalf.rectangle";
        if (![UIImage systemImageNamed:clipSymbol]) clipSymbol = @"rectangle.split.1x2";
        UIButton *clips = LauncherButton(target, clipSymbol, @"片段列表",
                                         @"YTTimeProbe.Clips", @selector(clips:));
        clips.hidden = !edgeControls;
        [host addSubview:clips];
        UIButton *logs = LauncherButton(target, @"doc.text", @"导出日志", @"YTFrameStep.Diagnostics", @selector(diagnostics:));
        logs.hidden = !edgeControls;
        [host addSubview:logs];
        UILabel *fpsLabel = [[UILabel alloc] initWithFrame:CGRectMake(44, 0, fpsWidth, 44)];
        fpsLabel.font = fpsFont;
        fpsLabel.textColor = UIColor.whiteColor;
        fpsLabel.textAlignment = NSTextAlignmentCenter;
        fpsLabel.accessibilityIdentifier = @"YTFrameStep.FrameRate";
        fpsLabel.isAccessibilityElement = YES;
        [host addSubview:fpsLabel];
        objc_setAssociatedObject(controls, &LauncherHostKey, host, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [UIView performWithoutAnimation:^{
        if ((visible || host.hidden) && !CGRectEqualToRect(host.frame, frame)) host.frame = frame;
        host.subviews[1].hidden = !hasClips;
        host.subviews[1].frame = CGRectMake(clipsX, 0, 44, 44);
        host.subviews[2].frame = CGRectMake(logsX, 0, 44, 44);
        UILabel *fpsLabel = (UILabel *)host.subviews[3];
        if (visible && ![fpsLabel.text isEqualToString:fpsText]) fpsLabel.text = fpsText;
        if (![objc_getAssociatedObject(host, &LauncherConfigurationKey) isEqual:configuration]) {
            for (UIView *child in host.subviews) {
                if ([child isKindOfClass:UIButton.class])
                    SetLauncherIcon((UIButton *)child, objc_getAssociatedObject(child, &LauncherSymbolKey), configuration);
            }
            objc_setAssociatedObject(host, &LauncherConfigurationKey, configuration, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (host.superview != controls) [controls addSubview:host];
        host.hidden = NO;
    }];
    ShowLauncher(host, visible);
}

static void VisibilityChanged(UIView *view, BOOL shown) {
    objc_setAssociatedObject(view, &VisibilityKey, @(shown), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if ([view isKindOfClass:ControlsClass]) {
        UIView *host = objc_getAssociatedObject(view, &LauncherHostKey);
        if (shown) [view setNeedsLayout];
        ShowLauncher(host, shown && !IsLive(PlayerController(PlayerView(view))));
        return;
    }
    for (UIView *child in view.subviews) VisibilityChanged(child, shown);
}

static void ReplaceMethod(Class cls, SEL selector, Method method, IMP hook) {
    const char *signature = method_getTypeEncoding(method);
    if (!class_addMethod(cls, selector, hook, signature)) class_replaceMethod(cls, selector, hook, signature);
}

static char MethodArgument(Method method, unsigned index) {
    char encoding[32] = {};
    method_getArgumentType(method, index, encoding, sizeof(encoding));
    return encoding[0];
}

static BOOL IsTimeArgument(Method method, unsigned index) {
    char encoding[64] = {};
    method_getArgumentType(method, index, encoding, sizeof(encoding));
    return encoding[0] == '{' && strstr(encoding, "=qiIq}") != NULL;
}

static Method RenderVoidMethod(Class cls, SEL selector, unsigned count) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != count) return NULL;
    char result[8] = {};
    method_getReturnType(method, result, sizeof(result));
    return result[0] == 'v' ? method : NULL;
}

static void InstallRenderMethod(Class cls, SEL selector, Method method, IMP replacement) {
    ReplaceMethod(cls, selector, method, replacement);
    [RenderHooks addObject:[NSString stringWithFormat:@"%@ %@", NSStringFromClass(cls), NSStringFromSelector(selector)]];
}

static void EndBookmarkScope(YTBookmarkScope *scope, NSString *reason) {
    @synchronized (scope) {
        if (!ScopeIsCurrent(scope)) return;
        [scope invalidate:reason];
        DetachScopedRenderer(scope);
        DetachScopedHost(scope);
        objc_setAssociatedObject(scope.player, &ScopedBookmarkKey, nil, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(scope.video, &ScopedBookmarkKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
}

static void ConfirmScopeAfterNativeActivation(UIViewController *controller, id video) {
    UIView *player = ReadObject(controller, @"playerView");
    if (![player isKindOfClass:PlayerViewClass]) return;
    YTBookmarkScope *scope = objc_getAssociatedObject(player, &ScopedBookmarkKey);
    @synchronized (scope) {
        if (!ScopeIsCurrent(scope)) return;
        if (scope.video != video || ReadObject(controller, @"activeVideo") != video) {
            [scope recordEvent:@"activation-video-object-mismatch"];
            return;
        }
        if (IsLive(controller)) return;
        NSString *currentID = VideoID(controller);
        if (scope.videoID.length && currentID.length && ![scope.videoID isEqualToString:currentID]) {
            [scope recordEvent:@"activation-video-id-mismatch"];
            return;
        }
        id renderingView = ReadObject(player, @"renderingView");
        if (renderingView) AttachScopedHost(scope, renderingView);
        id host = scope.host;
        if (!host) {
            [scope recordEvent:@"activation-no-render-host"];
            return;
        }
        if (scope.renderer && !scope.awaitingSource) {
            [scope recordEvent:@"activation-already-bound"];
            return;
        }
        id layer = ReadObject(host, @"displayLayer");
        if (!ReadObject(layer, @"sampleBufferRenderer")) {
            [scope recordEvent:@"activation-no-renderer"];
            return;
        }
        // Start collecting new submissions after YouTube confirms this player and video.
        [scope invalidate:@"bound-by-native-video-activation"];
        BindScopedRenderer(host, nil, nil, YES);
    }
}

static void InstallBookmarkLifecycle(void) {
    Class videoClass = NSClassFromString(@"YTSingleVideoController");
    SEL activate = NSSelectorFromString(@"activateWithPlayerView:playerStatus:autoplay:playlistID:hostCPN:");
    Method method = RenderVoidMethod(videoClass, activate, 7);
    if (method && MethodArgument(method, 2) == '@' && MethodArgument(method, 3) == '@' &&
        MethodArgument(method, 4) == 'B' && MethodArgument(method, 5) == '@' && MethodArgument(method, 6) == '@') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id video, UIView *player, id status, BOOL autoplay, id playlist, id cpn) {
            if ([player isKindOfClass:PlayerViewClass]) {
                YTBookmarkScope *scope = objc_getAssociatedObject(player, &ScopedBookmarkKey);
                id controller = NSThread.isMainThread ? PlayerController(player) : nil;
                id data = ReadObject(video, @"videoData");
                id identifier = ReadObject(data, @"videoID");
                NSString *videoID = [identifier isKindOfClass:NSString.class] ? identifier : nil;
                BOOL live = ReadFlag(video, @"isPeggedToLive") == 1 || ReadFlag(video, @"isLive") == 1 ||
                    ReadFlag(data, @"isLive") == 1 || ReadObject(data, @"liveMetadata") != nil ||
                    (ReadObject(controller, @"activeVideo") == video && IsLive(controller));
                BOOL changedID = videoID.length && scope.videoID.length && ![scope.videoID isEqualToString:videoID];
                if (live || scope.video != video || changedID || !ScopeIsCurrent(scope)) {
                    EndBookmarkScope(scope, @"video-replaced");
                    EndBookmarkScope(objc_getAssociatedObject(video, &ScopedBookmarkKey), @"player-replaced");
                    if (!live) {
                        scope = [YTBookmarkScope new];
                        scope.player = player;
                        scope.video = video;
                        scope.videoID = videoID;
                        scope.selectedFormat = ReadObject(video, @"selectedVideoFormat");
                        objc_setAssociatedObject(player, &ScopedBookmarkKey, scope, OBJC_ASSOCIATION_RETAIN);
                        objc_setAssociatedObject(video, &ScopedBookmarkKey, scope, OBJC_ASSOCIATION_RETAIN);
                        AttachScopedHost(scope, ReadObject(player, @"renderingView"));
                    }
                }
            }
            ((void (*)(id, SEL, id, id, BOOL, id, id))original)(video, activate, player, status, autoplay, playlist, cpn);
            if ([player isKindOfClass:PlayerViewClass]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    id data = ReadObject(video,@"videoData");
                    NSString *identifier = ClipInfoID(data);
                    UIViewController *controller = PlayerController(player);
                    if (controller && identifier.length &&
                        (ReadFlag(video,@"isLive") == 1 || ReadFlag(video,@"isPeggedToLive") == 1 || LiveClipPayload(status,identifier))) {
                        objc_setAssociatedObject(controller,&LiveClipVideoKey,identifier,OBJC_ASSOCIATION_COPY_NONATOMIC);
                    }
                    if (identifier.length) YTConfirmShelfPlayback(identifier,controller);
                });
            }
        });
        InstallRenderMethod(videoClass, activate, method, hook);
    }

    SEL didActivate = NSSelectorFromString(@"playbackController:didActivateVideo:withPlaybackData:");
    method = RenderVoidMethod(PlayerControllerClass, didActivate, 5);
    if (method && MethodArgument(method, 2) == '@' && MethodArgument(method, 3) == '@' && MethodArgument(method, 4) == '@') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(UIViewController *controller, id playback, id video, id data) {
            ((void (*)(id, SEL, id, id, id))original)(controller, didActivate, playback, video, data);
            if (NSThread.isMainThread) ConfirmScopeAfterNativeActivation(controller, video);
            else {
                __weak UIViewController *weakController = controller;
                __weak id weakVideo = video;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIViewController *current = weakController;
                    id activated = weakVideo;
                    if (current && activated) ConfirmScopeAfterNativeActivation(current, activated);
                });
            }
        });
        InstallRenderMethod(PlayerControllerClass, didActivate, method, hook);
    }

    SEL rendering = NSSelectorFromString(@"setRenderingView:");
    method = RenderVoidMethod(PlayerViewClass, rendering, 3);
    if (method && MethodArgument(method, 2) == '@') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id player, id view) {
            YTBookmarkScope *scope = objc_getAssociatedObject(player, &ScopedBookmarkKey);
            AttachScopedHost(scope, view);
            ((void (*)(id, SEL, id))original)(player, rendering, view);
            if (scope && view && !scope.host) AttachScopedHost(scope, ReadObject(player, @"renderingView"));
        });
        InstallRenderMethod(PlayerViewClass, rendering, method, hook);
    }

    SEL quality = NSSelectorFromString(@"playerItem:didSelectVideoFormat:");
    method = RenderVoidMethod(videoClass, quality, 4);
    if (method && MethodArgument(method, 2) == '@' && MethodArgument(method, 3) == '@') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id video, id item, id format) {
            YTBookmarkScope *scope = objc_getAssociatedObject(video, &ScopedBookmarkKey);
            @synchronized (scope) {
                if (format && ScopeIsCurrent(scope)) {
                    id previous = scope.selectedFormat;
                    if (previous && ![previous isEqual:format]) [scope invalidate:@"selected-quality-changed"];
                    scope.selectedFormat = format;
                }
            }
            ((void (*)(id, SEL, id, id))original)(video, quality, item, format);
        });
        InstallRenderMethod(videoClass, quality, method, hook);
    }

    SEL liveChanged = NSSelectorFromString(@"playerItem:peggedToLiveDidChange:");
    method = RenderVoidMethod(videoClass, liveChanged, 4);
    if (method && MethodArgument(method, 2) == '@' && MethodArgument(method, 3) == 'B') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id video, id item, BOOL live) {
            if (live) EndBookmarkScope(objc_getAssociatedObject(video, &ScopedBookmarkKey), @"live-playback");
            ((void (*)(id, SEL, id, BOOL))original)(video, liveChanged, item, live);
        });
        InstallRenderMethod(videoClass, liveChanged, method, hook);
    }
}

static YTBoundaryTrace *RenderTrace(id receiver) {
    YTBoundaryTrace *trace = objc_getAssociatedObject(receiver, &BoundaryTraceKey);
    if (trace.timeline || trace.sampleHold || trace.manualComparison || trace.pictureSamples) return trace;
    return objc_getAssociatedObject(receiver, &StepAuditKey);
}

static NSString *HostSampleDetails(id argument) {
    const char *encoding = @encode(CMSampleBufferRef);
    SEL selector = NSSelectorFromString(@"sampleBuffer");
    if (![argument isKindOfClass:HostSampleClass]) return [NSString stringWithFormat:@"argClass=%@", argument ? NSStringFromClass([argument class]) : @"nil"];
    Method method = TypedMethod(argument, selector, 2, '^', 0);
    char result[64] = {};
    if (method) method_getReturnType(method, result, sizeof(result));
    if (!method || strcmp(result, encoding) != 0) return @"sampleBuffer type unavailable";
    CMSampleBufferRef buffer = ((CMSampleBufferRef (*)(id, SEL))objc_msgSend)(argument, selector);
    CMItemCount count = buffer ? CMSampleBufferGetNumSamples(buffer) : 0;
    CMSampleTimingInfo last;
    BOOL lastValid = count > 0 && CMSampleBufferGetSampleTimingInfo(buffer, count - 1, &last) == noErr;
    return [NSString stringWithFormat:@"wrapper=%p buffer=%p count=%ld ptsFirst=%.9f ptsLast=%.9f decodedImage=%p",
        argument, buffer, (long)count, count ? CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)) : NAN,
        lastValid ? CMTimeGetSeconds(last.presentationTimeStamp) : NAN, count ? CMSampleBufferGetImageBuffer(buffer) : NULL];
}

static void InstallHostQueueMethod(NSString *name, unsigned objects, BOOL timeOffset) {
    SEL selector = NSSelectorFromString(name);
    Method method = RenderVoidMethod(HostRenderViewClass, selector, 2 + objects + timeOffset);
    if (!method) return;
    for (unsigned i = 0; i < objects; i++) if (MethodArgument(method, 2 + i) != '@') return;
    if (timeOffset && !IsTimeArgument(method, 2 + objects)) return;
    IMP original = method_getImplementation(method);
    IMP hook;
    if (timeOffset) {
        hook = imp_implementationWithBlock(^(id receiver, id source, id sample, CMTime offset) {
            YTBoundaryTrace *trace = RenderTrace(receiver);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host %@ receiver=%p source=%p offset=%.9f %@",
                name, receiver, source, CMTimeGetSeconds(offset), HostSampleDetails(sample)]];
            ((void (*)(id, SEL, id, id, CMTime))original)(receiver, selector, source, sample, offset);
        });
    } else if (objects == 2) {
        hook = imp_implementationWithBlock(^(id receiver, id source, id value) {
            YTBoundaryTrace *trace = RenderTrace(receiver);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host %@ receiver=%p source=%p %@",
                name, receiver, source, HostSampleDetails(value)]];
            ((void (*)(id, SEL, id, id))original)(receiver, selector, source, value);
        });
    } else if (objects == 1) {
        BOOL sample = [name isEqualToString:@"enqueueSampleBuffer:"];
        BOOL hostSeek = [name isEqualToString:@"frameSourceDidSeek:"];
        BOOL deactivate = [name isEqualToString:@"frameSourceDidDeactivate:"];
        hook = imp_implementationWithBlock(^(id receiver, id input) {
            if (sample) BindScopedRenderer(receiver, nil, nil, NO);
            if (deactivate) {
                YTBookmarkScope *scope = objc_getAssociatedObject(receiver, &ScopedHostKey);
                @synchronized (scope) {
                    if (ScopeIsCurrent(scope) && scope.host == receiver && (!scope.source || scope.source == input)) {
                        [scope invalidate:@"frame-source-deactivated"];
                        scope.awaitingSource = YES;
                        DetachScopedRenderer(scope);
                    }
                }
            }
            YTBoundaryTrace *trace = RenderTrace(receiver);
            if (hostSeek) {
                [trace.pictureSamples noteHostSeek];
                [objc_getAssociatedObject(receiver, &BookmarkSamplesKey) noteHostSeek];
                YTBookmarkScope *scope = objc_getAssociatedObject(receiver, &ScopedHostKey);
                @synchronized (scope) {
                    YTPictureSamples *confirmed = scope.confirmedPanelHistory;
                    if (ScopeIsCurrent(scope) && scope.host == receiver && scope.awaitingSource && input &&
                        confirmed && objc_getAssociatedObject(receiver, &BookmarkSamplesKey) == confirmed) {
                        id layer = ReadObject(receiver, @"displayLayer");
                        id renderer = ReadObject(layer, @"sampleBufferRenderer");
                        if (renderer && confirmed.renderer == renderer &&
                            objc_getAssociatedObject(renderer, &BookmarkSamplesKey) == confirmed) {
                            [scope invalidate:@"bound-by-confirmed-panel-seek"];
                            [confirmed noteHostSeek];
                            BindScopedRenderer(receiver, input, nil, YES);
                        }
                    }
                    if (ScopeIsCurrent(scope) && scope.host == receiver && !scope.awaitingSource && (!scope.source || scope.source == input)) {
                        [scope.history noteHostSeek];
                    }
                }
            }
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host %@ receiver=%p arg=%p %@",
                name, receiver, input, sample ? HostSampleDetails(input) : @""]];
            ((void (*)(id, SEL, id))original)(receiver, selector, input);
        });
    } else {
        hook = imp_implementationWithBlock(^(id receiver) {
            YTBoundaryTrace *trace = RenderTrace(receiver);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host %@ enter receiver=%p", name, receiver]];
            ((void (*)(id, SEL))original)(receiver, selector);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host %@ return receiver=%p", name, receiver]];
        });
    }
    InstallRenderMethod(HostRenderViewClass, selector, method, hook);
}

static void InstallSynchronizerObservers(void) {
    Class cls = AVSampleBufferRenderSynchronizer.class;
    SEL add = @selector(addRenderer:);
    Method addMethod = RenderVoidMethod(cls, add, 3);
    if (addMethod && MethodArgument(addMethod, 2) == '@') {
        IMP original = method_getImplementation(addMethod);
        IMP hook = imp_implementationWithBlock(^(AVSampleBufferRenderSynchronizer *sync, id renderer) {
            ((void (*)(id, SEL, id))original)(sync, add, renderer);
            RememberSynchronizer(renderer, sync);
            YTBoundaryTrace *trace = RenderTrace(renderer);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"sync add renderer=%p sync=%p", renderer, sync]];
        });
        InstallRenderMethod(cls, add, addMethod, hook);
    }

    for (NSString *name in @[@"setRate:", @"setRate:time:", @"setRate:time:atHostTime:"]) {
        SEL selector = NSSelectorFromString(name);
        unsigned count = [name isEqualToString:@"setRate:"] ? 3 : [name isEqualToString:@"setRate:time:"] ? 4 : 5;
        Method method = RenderVoidMethod(cls, selector, count);
        if (!method || MethodArgument(method, 2) != 'f' ||
            (count >= 4 && !IsTimeArgument(method, 3)) || (count == 5 && !IsTimeArgument(method, 4))) continue;
        IMP original = method_getImplementation(method);
        void (^noteRate)(id, float, CMTime, CMTime) = ^(id receiver, float rate, CMTime media, CMTime host) {
            YTBoundaryTrace *trace = RenderTrace(receiver);
            [trace.pictureSamples noteClockRate:rate target:media];
            [objc_getAssociatedObject(receiver, &BookmarkSamplesKey) noteClockRate:rate target:media];
            YTBookmarkScope *scope = objc_getAssociatedObject(receiver, &ScopedSyncKey);
            @synchronized (scope) {
                if (ScopeIsCurrent(scope) && scope.sync == receiver) [scope.history noteClockRate:rate target:media];
            }
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"sync %@ receiver=%p newRate=%.4f targetMedia=%.9f targetHost=%.9f",
                name, receiver, rate, CMTimeGetSeconds(media), CMTimeGetSeconds(host)]];
        };
        IMP hook;
        if (count == 3) {
            hook = imp_implementationWithBlock(^(id receiver, float rate) {
                noteRate(receiver, rate, kCMTimeInvalid, kCMTimeInvalid);
                ((void (*)(id, SEL, float))original)(receiver, selector, rate);
            });
        } else if (count == 4) {
            hook = imp_implementationWithBlock(^(id receiver, float rate, CMTime media) {
                noteRate(receiver, rate, media, kCMTimeInvalid);
                ((void (*)(id, SEL, float, CMTime))original)(receiver, selector, rate, media);
            });
        } else {
            hook = imp_implementationWithBlock(^(id receiver, float rate, CMTime media, CMTime host) {
                noteRate(receiver, rate, media, host);
                ((void (*)(id, SEL, float, CMTime, CMTime))original)(receiver, selector, rate, media, host);
            });
        }
        InstallRenderMethod(cls, selector, method, hook);
    }
}

static void InstallRenderObservation(void) {
    RenderHooks = [NSMutableArray array];
    HostRenderViewClass = NSClassFromString(@"HAMSBDLSampleBufferRenderingView");
    HostSampleClass = NSClassFromString(@"HAMSampleBuffer");
    InstallSynchronizerObservers();
    InstallBookmarkLifecycle();
    for (NSString *name in @[@"frameSourceDidActivate:synchronizer:", @"frameSource:synchronizerDidChange:"]) {
        SEL selector = NSSelectorFromString(name);
        Method method = RenderVoidMethod(HostRenderViewClass, selector, 4);
        if (!method || MethodArgument(method, 2) != '@' || MethodArgument(method, 3) != '@') continue;
        IMP original = method_getImplementation(method);
        BOOL activation = [name isEqualToString:@"frameSourceDidActivate:synchronizer:"];
        IMP hook = imp_implementationWithBlock(^(id receiver, id source, id sync) {
            BindScopedRenderer(receiver, source, sync, activation);
            YTBoundaryTrace *trace = RenderTrace(receiver);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host %@ receiver=%p source=%p synchronizer=%p:%@",
                name, receiver, source, sync, sync ? NSStringFromClass([sync class]) : @"nil"]];
            ((void (*)(id, SEL, id, id))original)(receiver, selector, source, sync);
        });
        InstallRenderMethod(HostRenderViewClass, selector, method, hook);
    }
    SEL trigger = NSSelectorFromString(@"createEnqueueBufferTrigger:");
    Method triggerMethod = RenderVoidMethod(HostRenderViewClass, trigger, 3);
    if (triggerMethod && IsTimeArgument(triggerMethod, 2)) {
        IMP original = method_getImplementation(triggerMethod);
        IMP hook = imp_implementationWithBlock(^(id receiver, CMTime target) {
            YTBoundaryTrace *trace = RenderTrace(receiver);
            if (trace) [trace recordEvent:[NSString stringWithFormat:@"host enqueue trigger receiver=%p time=%.9f",
                receiver, CMTimeGetSeconds(target)]];
            ((void (*)(id, SEL, CMTime))original)(receiver, trigger, target);
        });
        InstallRenderMethod(HostRenderViewClass, trigger, triggerMethod, hook);
    }
    for (NSString *name in @[@"frameSourceDidSeek:", @"frameSourceDidDeactivate:", @"frameSourceDidPause:", @"frameSourceDidUnpause:", @"enqueueSampleBuffer:"]) {
        InstallHostQueueMethod(name, 1, NO);
    }
    InstallHostQueueMethod(@"frameSource:didProduceSampleBuffer:", 2, NO);
    InstallHostQueueMethod(@"frameSource:didProduceSampleBuffer:withSampleTimeOffset:", 2, YES);
    for (NSString *name in @[@"flush", @"emptyQueuedSampleBuffers", @"enqueueQueuedSampleBuffersAndClearState", @"addLayerToSynchronizer", @"removeLayerFromSynchronizer"]) {
        InstallHostQueueMethod(name, 0, NO);
    }
}

static BOOL InstallTimelineTransport(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != 2) return NO;
    char result[8] = {};
    method_getReturnType(method, result, sizeof(result));
    if (result[0] != 'v') return NO;
    IMP original = method_getImplementation(method);
    IMP hook = imp_implementationWithBlock(^(id receiver) {
        YTBoundaryTrace *audit = objc_getAssociatedObject(receiver, &StepAuditKey);
        if (audit) [audit recordEvent:[NSString stringWithFormat:@"transport enter receiver=%@ selector=%@",
            NSStringFromClass(object_getClass(receiver)), NSStringFromSelector(selector)]];
        YTBoundaryTrace *trace = objc_getAssociatedObject(receiver, &BoundaryTraceKey);
        if (selector == @selector(play)) {
            [trace.sampleHold finishReplaying:YES reason:@"player play before original"];
        }
        if (!trace.timeline) {
            if (trace.manualComparison) [trace recordEvent:[NSString stringWithFormat:@"native %@ receiver=%p", NSStringFromSelector(selector), receiver]];
            ((void (*)(id, SEL))original)(receiver, selector);
        } else {
            NSString *description = [NSString stringWithFormat:@"%@ receiver=%p:%@ main=%d", NSStringFromSelector(selector),
                receiver, NSStringFromClass(object_getClass(receiver)), NSThread.isMainThread];
            RunTimelineCall(trace, description, NO, ^{ ((void (*)(id, SEL))original)(receiver, selector); });
        }
        __weak id observed = receiver;
        dispatch_async(dispatch_get_main_queue(), ^{
            NativeProbeAdd([NSString stringWithFormat:@"transport %@ receiver=%@ playing=%d paused=%d",
                NSStringFromSelector(selector),NSStringFromClass([observed class]),ReadFlag(observed,@"isPlaying"),ReadFlag(observed,@"isPaused")]);
            [VisibleTimePanel observeTransportChangeFrom:observed playing:selector == @selector(play)];
        });
    });
    ReplaceMethod(cls, selector, method, hook);
    return YES;
}

static void ObserveNativeSeekOnController(id receiver, double target, int source, void (^original)(void)) {
    if (PluginSeekInFlight || NativeSeekObservationInFlight || !NSThread.isMainThread ||
        ![receiver isKindOfClass:PlayerControllerClass]) {
        original();
        return;
    }
    UIViewController *controller = receiver;
    UIWindow *window = controller.viewIfLoaded.window;
    YTTimeStepPanel *panel = window ? objc_getAssociatedObject(window, &PanelKey) : nil;
    if (!panel) {
        original();
        return;
    }
    NativeSeekObservationInFlight = YES;
    [panel observeNativeSeekFrom:controller target:target source:source];
    original();
    NativeSeekObservationInFlight = NO;
}

static void ObserveTimelineSeek(id receiver, double target, void (^original)(void)) {
    YTBoundaryTrace *trace = objc_getAssociatedObject(receiver, &BoundaryTraceKey);
    YTSampleHold *hold = trace.sampleHold;
    if (hold.dynamic && isfinite(target)) {
        [hold finishReplaying:NO reason:@"player seek before original"];
        if (ManualSeekController == (uintptr_t)(__bridge void *)receiver) {
            ManualSeekController = 0;
            [hold armForTime:target];
        }
    } else if (isfinite(target) && fabs(target - 179.0 / 30.0) > ArrivalTolerance) {
        [hold finishReplaying:NO reason:@"player seek before original"];
    }
    if (!trace.timeline) {
        if (trace.manualComparison) [trace recordEvent:[NSString stringWithFormat:@"native seek enter receiver=%p target=%.9f", receiver, target]];
        ObserveNativeSeekOnController(receiver, target, -1, original);
        if (trace.manualComparison) [trace recordEvent:[NSString stringWithFormat:@"native seek return receiver=%p target=%.9f", receiver, target]];
        return;
    }
    NSString *description = [NSString stringWithFormat:@"seekToTime: receiver=%p:%@ target=%.9f main=%d",
        receiver, NSStringFromClass(object_getClass(receiver)), target, NSThread.isMainThread];
    RunTimelineCall(trace, description, NO, original);
}

static BOOL InstallTimelineSeek(Class cls) {
    SEL selector = NSSelectorFromString(@"seekToTime:");
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != 3) return NO;
    char result[8] = {}, argument[8] = {};
    method_getReturnType(method, result, sizeof(result));
    method_getArgumentType(method, 2, argument, sizeof(argument));
    if (result[0] != 'v' || (argument[0] != 'd' && argument[0] != 'f')) return NO;
    IMP original = method_getImplementation(method);
    IMP hook;
    if (argument[0] == 'd') {
        hook = imp_implementationWithBlock(^(id receiver, double target) {
            ObserveTimelineSeek(receiver, target, ^{ ((void (*)(id, SEL, double))original)(receiver, selector, target); });
        });
    } else {
        hook = imp_implementationWithBlock(^(id receiver, float target) {
            ObserveTimelineSeek(receiver, target, ^{ ((void (*)(id, SEL, float))original)(receiver, selector, target); });
        });
    }
    ReplaceMethod(cls, selector, method, hook);
    return YES;
}

static void InstallNativeSeekObservation(void) {
    SEL sourceSeek = NSSelectorFromString(@"seekToTime:seekSource:");
    Method method = RenderVoidMethod(PlayerControllerClass, sourceSeek, 4);
    if (method && MethodArgument(method, 2) == 'd' && MethodArgument(method, 3) == 'i') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id receiver, double target, int source) {
            ObserveNativeSeekOnController(receiver, target, source, ^{
                ((void (*)(id, SEL, double, int))original)(receiver, sourceSeek, target, source);
            });
        });
        InstallRenderMethod(PlayerControllerClass, sourceSeek, method, hook);
    }

    SEL toleranceSeek = NSSelectorFromString(@"seekToTime:toleranceBefore:toleranceAfter:seekSource:");
    method = RenderVoidMethod(PlayerControllerClass, toleranceSeek, 6);
    if (method && MethodArgument(method, 2) == 'd' && MethodArgument(method, 3) == 'd' &&
        MethodArgument(method, 4) == 'd' && MethodArgument(method, 5) == 'i') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id receiver, double target, double before, double after, int source) {
            ObserveNativeSeekOnController(receiver, target, source, ^{
                ((void (*)(id, SEL, double, double, double, int))original)(receiver, toleranceSeek, target, before, after, source);
            });
        });
        InstallRenderMethod(PlayerControllerClass, toleranceSeek, method, hook);
    }

    SEL videoSeek = NSSelectorFromString(@"seekInVideo:toTime:toleranceBefore:toleranceAfter:seekSource:");
    method = RenderVoidMethod(PlayerControllerClass, videoSeek, 7);
    if (method && MethodArgument(method, 2) == '@' && MethodArgument(method, 3) == 'd' &&
        MethodArgument(method, 4) == 'd' && MethodArgument(method, 5) == 'd' && MethodArgument(method, 6) == 'i') {
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id receiver, id video, double target, double before, double after, int source) {
            ObserveNativeSeekOnController(receiver, target, source, ^{
                ((void (*)(id, SEL, id, double, double, double, int))original)(receiver, videoSeek, video, target, before, after, source);
            });
        });
        InstallRenderMethod(PlayerControllerClass, videoSeek, method, hook);
    }
}

static void InstallBoundaryFlushObserver(Class cls) {
    SEL selector = RendererFlushSelector();
    Method method = RendererFlushMethod(cls);
    if (!method) return;
    IMP original = method_getImplementation(method);
    IMP hook = imp_implementationWithBlock(^(id receiver, BOOL removeImage, void (^completion)(void)) {
        YTBoundaryTrace *trace = objc_getAssociatedObject(receiver, &BoundaryTraceKey) ?:
            objc_getAssociatedObject(receiver, &StepAuditKey);
        YTRewindTrace *rewind = objc_getAssociatedObject(receiver, &RewindProbeKey);
        [rewind rendererFlush:receiver removeImage:removeImage hasCallback:completion != nil];
        if (!trace && rewind.tracePresentation) trace = rewind;
        YTBookmarkScope *scope = objc_getAssociatedObject(receiver, &ScopedRendererKey);
        @synchronized (scope) {
            [objc_getAssociatedObject(receiver, &BookmarkSamplesKey) reset];
            if (ScopeIsCurrent(scope) && scope.renderer == receiver) [scope flushed];
        }
        if (!trace) {
            ((void (*)(id, SEL, BOOL, void (^)(void)))original)(receiver, selector, removeImage, completion);
            return;
        }
        CFTimeInterval request = CACurrentMediaTime();
        YTPictureSamples *samples = trace.pictureSamples;
        if (samples.renderer == receiver) [samples reset];
        [trace recordEvent:[NSString stringWithFormat:@"renderer flush enter receiver=%p request=%.6f removeImage=%d hasCallback=%d",
            receiver, request, removeImage, completion != nil]];
        if (trace.timeline && completion) {
            void (^callerCompletion)(void) = completion;
            __weak YTBoundaryTrace *weakTrace = trace;
            completion = ^{
                [weakTrace recordEvent:[NSString stringWithFormat:@"renderer flush callback request=%.6f", request]];
                callerCompletion();
            };
        }
        ((void (*)(id, SEL, BOOL, void (^)(void)))original)(receiver, selector, removeImage, completion);
        [trace recordEvent:[NSString stringWithFormat:@"renderer flush returned request=%.6f", request]];
    });
    ReplaceMethod(cls, selector, method, hook);
}

static BOOL InstallBoundaryEnqueue(Class cls, NSString *route) {
    SEL selector = @selector(enqueueSampleBuffer:);
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != 3) return NO;
    IMP original = method_getImplementation(method);
    BOOL rendererRoute = [route isEqualToString:@"renderer"];
    IMP hook = imp_implementationWithBlock(^(id receiver, CMSampleBufferRef buffer) {
        YTBoundaryTrace *trace = objc_getAssociatedObject(receiver, &BoundaryTraceKey);
        YTBoundaryTrace *audit = rendererRoute ? objc_getAssociatedObject(receiver, &StepAuditKey) : nil;
        YTPictureSamples *history = trace.pictureSamples;
        if (buffer && history.renderer == receiver) [history observe:buffer];
        YTSampleHold *hold = trace.sampleHold;
        if (buffer && rendererRoute && trace.manualComparison && hold.renderer == receiver) {
            [trace record:buffer route:@"renderer-intercepted"];
        }
        if (buffer && hold.renderer == receiver) {
            [audit record:buffer route:@"renderer-before-hold"];
            __weak YTBoundaryTrace *weakTrace = trace;
            [hold submit:buffer renderer:receiver original:^(id target, CMSampleBufferRef sample) {
                [weakTrace record:sample route:route];
                YTRewindTrace *rewind = nil;
                CFTimeInterval targetSubmission = 0;
                if (rendererRoute && sample) {
                    [objc_getAssociatedObject(target, &StepAuditKey) record:sample route:@"renderer-submit"];
                    rewind = objc_getAssociatedObject(target, &RewindProbeKey);
                    targetSubmission = [rewind observeSubmission:sample];
                    ObserveBookmarkSubmission(target, sample);
                }
                CFTimeInterval enteredAt = targetSubmission ? CACurrentMediaTime() : 0;
                ((void (*)(id, SEL, CMSampleBufferRef))original)(target, selector, sample);
                if (targetSubmission) [rewind rendererEnqueueReturnedForSubmission:targetSubmission enteredAt:enteredAt];
            }];
            return;
        }
        CMSampleBufferRef copy = trace && buffer ? [trace copyFlashBuffer:buffer route:route] : NULL;
        CMSampleBufferRef submitted = copy ?: buffer;
        if (trace && submitted) {
            NSString *source = route;
            if (trace.timeline) {
                source = [NSString stringWithFormat:@"%@ receiver=%p sampleBuffer=%p image=%p",
                    route, receiver, submitted, CMSampleBufferGetImageBuffer(submitted)];
            }
            [trace record:submitted route:source];
        }
        YTRewindTrace *rewind = nil;
        CFTimeInterval targetSubmission = 0;
        if (rendererRoute && submitted) {
            [audit record:submitted route:@"renderer-submit"];
            rewind = objc_getAssociatedObject(receiver, &RewindProbeKey);
            targetSubmission = [rewind observeSubmission:submitted];
            ObserveBookmarkSubmission(receiver, submitted);
        }
        CFTimeInterval enteredAt = targetSubmission ? CACurrentMediaTime() : 0;
        ((void (*)(id, SEL, CMSampleBufferRef))original)(receiver, selector, submitted);
        if (targetSubmission) [rewind rendererEnqueueReturnedForSubmission:targetSubmission enteredAt:enteredAt];
        if (copy) CFRelease(copy);
    });
    ReplaceMethod(cls, selector, method, hook);
    return YES;
}

static void InstallVisibility(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != 3) return;
    char type[8] = {};
    method_getArgumentType(method, 2, type, sizeof(type));
    if (type[0] != 'B' && type[0] != 'c') return;
    IMP original = method_getImplementation(method);
    IMP hook = imp_implementationWithBlock(^(UIView *view, BOOL value) {
        ((void (*)(id, SEL, BOOL))original)(view, selector, value);
        VisibilityChanged(view, selector == @selector(setHidden:) ? !view.hidden : value);
    });
    ReplaceMethod(cls, selector, method, hook);
}

__attribute__((constructor))
static void StartYTFrameStep(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.google.ios.youtube"]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ControlsClass = NSClassFromString(@"YTMainAppControlsOverlayView");
        PlayerViewClass = NSClassFromString(@"YTPlayerView");
        PlayerControllerClass = NSClassFromString(@"YTPlayerViewController");
        SEL layout = @selector(layoutSubviews);
        Method method = ControlsClass ? class_getInstanceMethod(ControlsClass, layout) : NULL;
        if (!method || !PlayerViewClass || !PlayerControllerClass) return;
        LayerEnqueueHook = InstallBoundaryEnqueue(AVSampleBufferDisplayLayer.class, @"layer");
        Class renderer = NSClassFromString(@"AVSampleBufferVideoRenderer");
        RendererEnqueueHook = InstallBoundaryEnqueue(renderer, @"renderer");
        InstallBoundaryFlushObserver(renderer);
        InstallRenderObservation();
        InstallNativeButtonEventProbe();
        PlayerPlayHook = InstallTimelineTransport(PlayerControllerClass, @selector(play));
        PlayerPauseHook = InstallTimelineTransport(PlayerControllerClass, @selector(pause));
        PlayerSeekHook = InstallTimelineSeek(PlayerControllerClass);
        InstallNativeSeekObservation();
        Class video = NSClassFromString(@"YTSingleVideoController");
        VideoPlayHook = InstallTimelineTransport(video, @selector(play));
        VideoPauseHook = InstallTimelineTransport(video, @selector(pause));
        VideoSeekHook = InstallTimelineSeek(video);
        IMP original = method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(UIView *view) {
            ((void (*)(id, SEL))original)(view, layout);
            LayoutLauncher(view);
        });
        ReplaceMethod(ControlsClass, layout, method, hook);
        SEL moved = @selector(didMoveToWindow);
        Method moveMethod = RenderVoidMethod(PlayerViewClass, moved, 2);
        if (moveMethod) {
            IMP originalMove = method_getImplementation(moveMethod);
            IMP moveHook = imp_implementationWithBlock(^(UIView *player) {
                ((void (*)(id, SEL))originalMove)(player, moved);
                UIWindow *window = player.window;
                if (window) {
                    YTTimeStepPanel *panel = objc_getAssociatedObject(window, &PanelKey) ?: VisibleTimePanel;
                    if (panel) [panel considerPlayer:player inWindow:window];
                }
            });
            ReplaceMethod(PlayerViewClass, moved, moveMethod, moveHook);
        }
        InstallVisibility(ControlsClass, @selector(setHidden:));
        Class outer = NSClassFromString(@"YTMainAppVideoPlayerOverlayView");
        for (NSString *name in @[@"setOverlayVisible:", @"setControlsOverlayVisible:"]) {
            SEL selector = NSSelectorFromString(name);
            InstallVisibility(ControlsClass, selector);
            if (outer != ControlsClass) InstallVisibility(outer, selector);
        }
    });
}
