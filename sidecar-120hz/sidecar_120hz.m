#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

static BOOL gLoggingEnabled = NO;
static FILE *gLogFile = NULL;
static dispatch_queue_t gLogQueue = NULL;
static NSLock *gStatsLock = nil;

static NSMutableArray<NSNumber *> *gDisplayLinkTs = nil;
static NSMutableArray<NSNumber *> *gMetalTs = nil;
static atomic_uint_fast64_t gInFlightDrops = 0;
static atomic_uint_fast64_t gPresentedCount = 0;
static atomic_uint_fast64_t gSkippedPresentCount = 0;

static atomic_int gActive120LinkCount = 0;
static atomic_uint_fast64_t gVSyncEpoch = 0;
static atomic_uint_fast64_t gLast120TickBits = 0;
static os_unfair_lock gEpochLock = OS_UNFAIR_LOCK_INIT;
static double gLastEpochAdvanceTime = 0.0;

static os_unfair_lock gLayerLock = OS_UNFAIR_LOCK_INIT;
__weak static CAMetalLayer *gGameMetalLayer = nil;
static double gGameMetalLayerArea = 0.0;

static double gNextDrawableWaitSumMs = 0.0;
static double gNextDrawableWaitMaxMs = 0.0;
static NSUInteger gNextDrawableWaitCount = 0;
static double gRepaintSumMs = 0.0;
static double gRepaintMaxMs = 0.0;
static NSUInteger gRepaintCount = 0;

static CGSize gLastDrawableSize = {0, 0};
static int gLastDisplaySync = -1;
static double gLastEffectiveHz = 0.0;
static double gLastBaseOffsetMs = 0.0;
static NSMutableSet<NSString *> *gActiveTargets = nil;

static const void * const kDLStateKey = &kDLStateKey;
static const void * const kMetalLayerStateKey = &kMetalLayerStateKey;
static const void * const kDrawableDecisionKey = &kDrawableDecisionKey;

static NSNumber *gTagSkip = nil;
static NSNumber *gTagPresent = nil;
static NSNumber *gTagPresented = nil;
static NSNumber *gTagSkipped = nil;

static IMP replaceInstanceMethod(Class cls, SEL sel, IMP newImp);
static IMP replaceClassMethod(Class cls, SEL sel, IMP newImp);

static inline uint64_t doubleToBits(double v) {
    uint64_t b = 0;
    memcpy(&b, &v, sizeof(b));
    return b;
}

static inline double bitsToDouble(uint64_t b) {
    double v = 0.0;
    memcpy(&v, &b, sizeof(v));
    return v;
}

static inline BOOL isAny120LinkActivelyTicking(void) {
    if (atomic_load(&gActive120LinkCount) <= 0) return NO;
    double lastTick = bitsToDouble(atomic_load(&gLast120TickBits));
    if (lastTick <= 0.0) return NO;
    return (CACurrentMediaTime() - lastTick) < 0.25;
}

static inline void advanceVSyncEpochIfNeeded(double nowA, double effDur) {
    os_unfair_lock_lock(&gEpochLock);
    if ((nowA - gLastEpochAdvanceTime) >= (effDur * 0.5)) {
        gLastEpochAdvanceTime = nowA;
        atomic_fetch_add(&gVSyncEpoch, 1);
    }
    os_unfair_lock_unlock(&gEpochLock);
    atomic_store(&gLast120TickBits, doubleToBits(nowA));
}

static void writeLog(NSString *line) {
    if (!gLoggingEnabled || !gLogQueue) return;
    NSString *copy = [line copy];
    dispatch_async(gLogQueue, ^{
        if (!gLogFile) return;
        fprintf(gLogFile, "[%.3f] %s\n", CACurrentMediaTime(), [copy UTF8String]);
        fflush(gLogFile);
    });
}

static int cmpDbl(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    return (da > db) - (da < db);
}

static NSString *computeWindowStats(NSString *tag, NSArray<NSNumber *> *samples) {
    NSUInteger n = samples.count;
    if (n < 2) {
        return [NSString stringWithFormat:@"%@ events=%lu", tag, (unsigned long)n];
    }
    double *dts = (double *)malloc(sizeof(double) * (n - 1));
    if (!dts) {
        return [NSString stringWithFormat:@"%@ events=%lu (oom)", tag, (unsigned long)n];
    }
    NSUInteger valid = 0;
    for (NSUInteger i = 1; i < n; i++) {
        double dtMs = ([samples[i] doubleValue] - [samples[i - 1] doubleValue]) * 1000.0;
        if (dtMs > 0.2 && dtMs < 500.0) {
            dts[valid++] = dtMs;
        }
    }
    if (valid == 0) {
        free(dts);
        return [NSString stringWithFormat:@"%@ events=%lu (no valid dt)", tag, (unsigned long)n];
    }
    qsort(dts, valid, sizeof(double), cmpDbl);
    double sum = 0.0;
    for (NSUInteger i = 0; i < valid; i++) sum += dts[i];
    double minMs = dts[0];
    double maxMs = dts[valid - 1];
    double p50Ms = dts[valid / 2];
    double avgMs = sum / (double)valid;
    double hzP50 = p50Ms > 0 ? 1000.0 / p50Ms : 0.0;
    double hzAvg = avgMs > 0 ? 1000.0 / avgMs : 0.0;
    free(dts);
    return [NSString stringWithFormat:@"%@ n=%lu Hz(p50)=%.1f Hz(avg)=%.1f p50=%.2fms avg=%.2fms min=%.2fms max=%.2fms",
            tag, (unsigned long)n, hzP50, hzAvg, p50Ms, avgMs, minMs, maxMs];
}

// MARK: - 120Hz Screen Capability

static IMP gOrigUIScreenMaxFPS = NULL;
static NSInteger swizzled_UIScreen_maxFPS(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return 120;
}

static IMP gOrigNSScreenMaxFPS = NULL;
static NSInteger swizzled_NSScreen_maxFPS(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return 120;
}

// MARK: - Per-Layer Metal State & VSync-Epoch Drawable Tagging

@interface SidecarMetalLayerState : NSObject {
@public
    os_unfair_lock _lock;
    BOOL _hasRecordedDesiredSync;
    BOOL _gameDesiredDisplaySync;
    BOOL _displaySyncForcedOff;
    BOOL _is60HzScreen;
    BOOL _isVisibleWindowLayer;
    BOOL _hasCheckedWindow;
    double _lastScreenCheckTime;
    double _drawableArea;
    uint64_t _lastPresentedEpoch;
    double _lastPresentedTime;
}
@end

@implementation SidecarMetalLayerState
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _hasRecordedDesiredSync = NO;
        _gameDesiredDisplaySync = YES;
        _displaySyncForcedOff = NO;
        _is60HzScreen = YES;
        _isVisibleWindowLayer = NO;
        _hasCheckedWindow = NO;
        _lastScreenCheckTime = 0.0;
        _drawableArea = 0.0;
        _lastPresentedEpoch = 0;
        _lastPresentedTime = 0.0;
    }
    return self;
}
@end

static SidecarMetalLayerState *getOrCreateMetalLayerState(id layer) {
    if (!layer) return nil;
    SidecarMetalLayerState *st = objc_getAssociatedObject(layer, kMetalLayerStateKey);
    if (st) return st;
    SidecarMetalLayerState *created = [[SidecarMetalLayerState alloc] init];
    os_unfair_lock_lock(&gLayerLock);
    st = objc_getAssociatedObject(layer, kMetalLayerStateKey);
    if (!st) {
        objc_setAssociatedObject(layer, kMetalLayerStateKey, created, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        st = created;
    }
    os_unfair_lock_unlock(&gLayerLock);
    return st;
}

static void scheduleMainThreadLayerCheck(CAMetalLayer *layer, SidecarMetalLayerState *st) {
    if (!layer || !st) return;
    double now = CACurrentMediaTime();
    os_unfair_lock_lock(&st->_lock);
    BOOL shouldSchedule = ((now - st->_lastScreenCheckTime) >= 0.5);
    if (shouldSchedule) {
        st->_lastScreenCheckTime = now;
    }
    os_unfair_lock_unlock(&st->_lock);
    if (!shouldSchedule) return;

    __weak CAMetalLayer *weakLayer = layer;
    dispatch_async(dispatch_get_main_queue(), ^{
        CAMetalLayer *strongLayer = weakLayer;
        if (!strongLayer) return;

        CALayer *p = strongLayer;
        UIView *foundView = nil;
        for (int depth = 0; p && depth < 16; depth++) {
            id del = p.delegate;
            if (del && [del isKindOfClass:[UIView class]]) {
                foundView = (UIView *)del;
                break;
            }
            p = p.superlayer;
        }

        UIWindow *win = foundView ? foundView.window : nil;
        BOOL visible = (foundView != nil && win != nil && !foundView.hidden && !strongLayer.hidden && foundView.alpha > 0.01);
        BOOL is60 = YES;
        if (win && win.screen && gOrigUIScreenMaxFPS) {
            NSInteger hwFps = ((NSInteger (*)(id, SEL))gOrigUIScreenMaxFPS)(win.screen, @selector(maximumFramesPerSecond));
            is60 = (hwFps <= 0) ? YES : (hwFps >= 50 && hwFps <= 71);
        }

        SidecarMetalLayerState *layerState = objc_getAssociatedObject(strongLayer, kMetalLayerStateKey);
        if (!layerState) return;
        os_unfair_lock_lock(&layerState->_lock);
        layerState->_isVisibleWindowLayer = visible;
        layerState->_is60HzScreen = is60;
        layerState->_hasCheckedWindow = YES;
        os_unfair_lock_unlock(&layerState->_lock);

        if (!visible) {
            os_unfair_lock_lock(&gLayerLock);
            if (gGameMetalLayer == strongLayer) {
                gGameMetalLayer = nil;
                gGameMetalLayerArea = 0.0;
            }
            os_unfair_lock_unlock(&gLayerLock);
        }
    });
}

static void updatePrimaryMetalLayer(CAMetalLayer *layer, SidecarMetalLayerState *st) {
    if (!layer || !st) return;
    CGSize sz = layer.drawableSize;
    double area = (double)sz.width * (double)sz.height;

    os_unfair_lock_lock(&st->_lock);
    st->_drawableArea = area;
    BOOL checked = st->_hasCheckedWindow;
    BOOL visible = st->_isVisibleWindowLayer;
    os_unfair_lock_unlock(&st->_lock);

    os_unfair_lock_lock(&gLayerLock);
    CAMetalLayer *cur = gGameMetalLayer;
    if (checked && !visible) {
        if (cur == layer) {
            gGameMetalLayer = nil;
            gGameMetalLayerArea = 0.0;
        }
        os_unfair_lock_unlock(&gLayerLock);
        return;
    }

    if (cur == layer) {
        gGameMetalLayerArea = area;
        os_unfair_lock_unlock(&gLayerLock);
        return;
    }

    if (sz.width < 600.0 || sz.height < 400.0) {
        os_unfair_lock_unlock(&gLayerLock);
        return;
    }

    BOOL curHidden = NO;
    if (cur) {
        SidecarMetalLayerState *curSt = objc_getAssociatedObject(cur, kMetalLayerStateKey);
        if (curSt) {
            os_unfair_lock_lock(&curSt->_lock);
            curHidden = (curSt->_hasCheckedWindow && !curSt->_isVisibleWindowLayer);
            os_unfair_lock_unlock(&curSt->_lock);
        }
    }

    if (!cur || curHidden || area > (gGameMetalLayerArea * 1.05)) {
        gGameMetalLayer = layer;
        gGameMetalLayerArea = area;
    }
    os_unfair_lock_unlock(&gLayerLock);
}

static BOOL isPrimaryMetalLayer(id layer) {
    if (!layer) return NO;
    os_unfair_lock_lock(&gLayerLock);
    BOOL match = (layer == gGameMetalLayer);
    os_unfair_lock_unlock(&gLayerLock);
    return match;
}

static BOOL isGameDrawable(id drawable) {
    if (!drawable || ![drawable respondsToSelector:@selector(layer)]) return NO;
    id layer = ((id (*)(id, SEL))objc_msgSend)(drawable, @selector(layer));
    return isPrimaryMetalLayer(layer);
}

static IMP gOrigMetalSetDisplaySyncEnabled = NULL;
static void swizzled_Metal_setDisplaySyncEnabled(id self, SEL _cmd, BOOL enabled) {
    SidecarMetalLayerState *st = getOrCreateMetalLayerState(self);
    BOOL targetEnabled = enabled;
    os_unfair_lock_lock(&st->_lock);
    st->_gameDesiredDisplaySync = enabled;
    st->_hasRecordedDesiredSync = YES;
    if (st->_displaySyncForcedOff) {
        targetEnabled = NO;
    }
    os_unfair_lock_unlock(&st->_lock);

    if (gOrigMetalSetDisplaySyncEnabled) {
        ((void (*)(id, SEL, BOOL))gOrigMetalSetDisplaySyncEnabled)(self, _cmd, targetEnabled);
    }
    if (gLoggingEnabled && isPrimaryMetalLayer(self)) {
        [gStatsLock lock];
        gLastDisplaySync = targetEnabled ? 1 : 0;
        [gStatsLock unlock];
    }
}

static void syncDisplaySyncForLayer(CAMetalLayer *layer, SidecarMetalLayerState *st, BOOL wantBypass) {
    SEL setSyncSel = NSSelectorFromString(@"setDisplaySyncEnabled:");
    SEL getSyncSel = NSSelectorFromString(@"displaySyncEnabled");
    if (![layer respondsToSelector:setSyncSel]) return;

    os_unfair_lock_lock(&st->_lock);
    BOOL alreadyForced = st->_displaySyncForcedOff;
    BOOL needInitialRead = (wantBypass && !alreadyForced && !st->_hasRecordedDesiredSync);
    BOOL desired = st->_gameDesiredDisplaySync;
    os_unfair_lock_unlock(&st->_lock);

    if (wantBypass == alreadyForced) return;

    if (needInitialRead && [layer respondsToSelector:getSyncSel]) {
        BOOL currentSync = ((BOOL (*)(id, SEL))objc_msgSend)(layer, getSyncSel);
        os_unfair_lock_lock(&st->_lock);
        if (!st->_hasRecordedDesiredSync) {
            st->_gameDesiredDisplaySync = currentSync;
            st->_hasRecordedDesiredSync = YES;
        }
        os_unfair_lock_unlock(&st->_lock);
    }

    BOOL applySync = YES;
    os_unfair_lock_lock(&st->_lock);
    if (wantBypass) {
        st->_displaySyncForcedOff = YES;
        applySync = NO;
    } else {
        st->_displaySyncForcedOff = NO;
        applySync = st->_hasRecordedDesiredSync ? st->_gameDesiredDisplaySync : desired;
    }
    os_unfair_lock_unlock(&st->_lock);

    if (gOrigMetalSetDisplaySyncEnabled) {
        ((void (*)(id, SEL, BOOL))gOrigMetalSetDisplaySyncEnabled)(layer, setSyncSel, applySync);
    } else {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, setSyncSel, applySync);
    }

    if (gLoggingEnabled && isPrimaryMetalLayer(layer)) {
        [gStatsLock lock];
        gLastDisplaySync = applySync ? 1 : 0;
        [gStatsLock unlock];
    }
}

// MARK: - MTLCommandBuffer Hook via Runtime Class Discovery

static _Thread_local int tCBHookDepth = 0;

static CFMutableSetRef getHookedMethodSet(void) {
    static CFMutableSetRef set = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
    });
    return set;
}

static BOOL consumeDrawablePresentDecision(id<MTLDrawable> drawable) {
    NSNumber *tag = drawable ? objc_getAssociatedObject(drawable, kDrawableDecisionKey) : nil;
    if (!tag) {
        if (gLoggingEnabled && tCBHookDepth == 0 && isGameDrawable(drawable)) {
            atomic_fetch_add(&gPresentedCount, 1);
        }
        return YES;
    }
    NSInteger v = [tag integerValue];
    if (v == 0 || v == -1) {
        if (v == 0) {
            objc_setAssociatedObject(drawable, kDrawableDecisionKey, gTagSkipped, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (gLoggingEnabled && tCBHookDepth == 0) atomic_fetch_add(&gSkippedPresentCount, 1);
        }
        return NO;
    }
    if (v == 1) {
        objc_setAssociatedObject(drawable, kDrawableDecisionKey, gTagPresented, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (gLoggingEnabled && tCBHookDepth == 0) atomic_fetch_add(&gPresentedCount, 1);
    }
    return YES;
}

static NSUInteger hookCommandBufferClassHierarchy(Class cls, CFMutableSetRef hookedMethods) {
    NSUInteger hooked = 0;
    SEL sPresent = @selector(presentDrawable:);
    SEL sAfterMin = @selector(presentDrawable:afterMinimumDuration:);
    SEL sAtTime = @selector(presentDrawable:atTime:);

    for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int mc = 0;
        Method *methods = class_copyMethodList(c, &mc);
        if (!methods) continue;

        for (unsigned int i = 0; i < mc; i++) {
            Method m = methods[i];
            SEL name = method_getName(m);
            if (name != sPresent && name != sAfterMin && name != sAtTime) continue;
            if (CFSetContainsValue(hookedMethods, m)) continue;

            IMP origIMP = method_getImplementation(m);
            if (!origIMP) continue;

            IMP newIMP = NULL;
            if (name == sPresent) {
                newIMP = imp_implementationWithBlock(^void(id selfObj, id<MTLDrawable> drawable) {
                    if (!consumeDrawablePresentDecision(drawable)) return;
                    tCBHookDepth++;
                    ((void (*)(id, SEL, id))origIMP)(selfObj, sPresent, drawable);
                    tCBHookDepth--;
                });
            } else if (name == sAfterMin) {
                newIMP = imp_implementationWithBlock(^void(id selfObj, id<MTLDrawable> drawable, CFTimeInterval duration) {
                    BOOL tagged = (drawable && objc_getAssociatedObject(drawable, kDrawableDecisionKey) != nil);
                    if (!consumeDrawablePresentDecision(drawable)) return;
                    tCBHookDepth++;
                    if (tagged) {
                        ((void (*)(id, SEL, id))objc_msgSend)(selfObj, sPresent, drawable);
                    } else {
                        ((void (*)(id, SEL, id, CFTimeInterval))origIMP)(selfObj, sAfterMin, drawable, duration);
                    }
                    tCBHookDepth--;
                });
            } else if (name == sAtTime) {
                newIMP = imp_implementationWithBlock(^void(id selfObj, id<MTLDrawable> drawable, CFTimeInterval presentationTime) {
                    BOOL tagged = (drawable && objc_getAssociatedObject(drawable, kDrawableDecisionKey) != nil);
                    if (!consumeDrawablePresentDecision(drawable)) return;
                    tCBHookDepth++;
                    if (tagged) {
                        ((void (*)(id, SEL, id))objc_msgSend)(selfObj, sPresent, drawable);
                    } else {
                        ((void (*)(id, SEL, id, CFTimeInterval))origIMP)(selfObj, sAtTime, drawable, presentationTime);
                    }
                    tCBHookDepth--;
                });
            }

            if (newIMP) {
                method_setImplementation(m, newIMP);
                CFSetAddValue(hookedMethods, m);
                hooked++;
            }
        }
        free(methods);
    }
    return hooked;
}

static void installCommandBufferHooksOnce(CAMetalLayer *layerHint) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFMutableSetRef hookedMethods = getHookedMethodSet();
        Protocol *cbProto = @protocol(MTLCommandBuffer);
        unsigned int numClasses = 0;
        Class *classes = objc_copyClassList(&numClasses);
        NSUInteger totalHooked = 0;
        NSUInteger matchedClasses = 0;

        if (classes) {
            for (unsigned int i = 0; i < numClasses; i++) {
                Class cls = classes[i];
                if (class_conformsToProtocol(cls, cbProto)) {
                    matchedClasses++;
                    totalHooked += hookCommandBufferClassHierarchy(cls, hookedMethods);
                }
            }
            free(classes);
        }

        if (totalHooked == 0) {
            id<MTLDevice> dev = (layerHint && layerHint.device) ? layerHint.device : MTLCreateSystemDefaultDevice();
            id<MTLCommandQueue> q = dev ? [dev newCommandQueue] : nil;
            id<MTLCommandBuffer> cb = q ? [q commandBuffer] : nil;
            if (cb) {
                totalHooked += hookCommandBufferClassHierarchy([cb class], hookedMethods);
            }
        }

        if (gLoggingEnabled) {
            writeLog([NSString stringWithFormat:@"Hooked MTLCommandBuffer classes=%lu methods=%lu",
                      (unsigned long)matchedClasses, (unsigned long)totalHooked]);
        }
    });
}

static IMP gOrigMetalNextDrawable = NULL;
static id swizzled_Metal_nextDrawable(id self, SEL _cmd) {
    CAMetalLayer *layerSelf = (CAMetalLayer *)self;
    SidecarMetalLayerState *st = getOrCreateMetalLayerState(layerSelf);

    scheduleMainThreadLayerCheck(layerSelf, st);
    updatePrimaryMetalLayer(layerSelf, st);

    BOOL primary = isPrimaryMetalLayer(layerSelf);
    os_unfair_lock_lock(&st->_lock);
    BOOL is60HzScreen = st->_is60HzScreen;
    BOOL forcedOff = st->_displaySyncForcedOff;
    os_unfair_lock_unlock(&st->_lock);

    BOOL wantBypass = (primary && is60HzScreen && isAny120LinkActivelyTicking());
    if (primary || forcedOff) {
        syncDisplaySyncForLayer(layerSelf, st, wantBypass);
    }

    double t0 = gLoggingEnabled ? CACurrentMediaTime() : 0.0;
    id drawable = gOrigMetalNextDrawable ? ((id (*)(id, SEL))gOrigMetalNextDrawable)(self, _cmd) : nil;
    double now = (wantBypass || gLoggingEnabled) ? CACurrentMediaTime() : 0.0;

    if (drawable) {
        installCommandBufferHooksOnce(layerSelf);

        if (wantBypass) {
            uint64_t epoch = atomic_load(&gVSyncEpoch);
            BOOL doPresent = NO;
            os_unfair_lock_lock(&st->_lock);
            double dt = now - st->_lastPresentedTime;
            if (st->_lastPresentedTime == 0.0 ||
                (epoch != st->_lastPresentedEpoch && dt >= 0.0105) ||
                dt >= 0.022) {
                doPresent = YES;
                st->_lastPresentedEpoch = epoch;
                st->_lastPresentedTime = now;
            }
            os_unfair_lock_unlock(&st->_lock);

            objc_setAssociatedObject(drawable, kDrawableDecisionKey,
                                     doPresent ? gTagPresent : gTagSkip,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            objc_setAssociatedObject(drawable, kDrawableDecisionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }

    updatePrimaryMetalLayer(layerSelf, st);

    if (gLoggingEnabled && isPrimaryMetalLayer(layerSelf)) {
        CGSize sz = layerSelf.drawableSize;
        double waitMs = (now - t0) * 1000.0;
        [gStatsLock lock];
        [gMetalTs addObject:@(now)];
        gLastDrawableSize = sz;
        gNextDrawableWaitSumMs += waitMs;
        gNextDrawableWaitCount++;
        if (waitMs > gNextDrawableWaitMaxMs) gNextDrawableWaitMaxMs = waitMs;
        [gStatsLock unlock];
    }

    return drawable;
}

// MARK: - Real CADisplayLink + Associated SidecarDLState + CFRunLoopTimer Midpoint

typedef NS_ENUM(NSInteger, SidecarRateSource) {
    SidecarRateSourceNone = 0,
    SidecarRateSourceFPS,
    SidecarRateSourceRange,
    SidecarRateSourceFrameInterval,
};

@interface SidecarDLState : NSObject {
@public
    os_unfair_lock _lock;
    id _userTarget;
    SEL _userSelector;
    __weak CADisplayLink *_link;
    NSInteger _preferredFPS;
    CAFrameRateRange _preferredRange;
    SidecarRateSource _rateSource;
    NSInteger _frameInterval;
    BOOL _paused;
    BOOL _active120;
    BOOL _hasBaseOffset;
    double _baseOffset;
    BOOL _inSyntheticTick;
    CFTimeInterval _syntheticTimestamp;
    CFTimeInterval _syntheticDuration;
    CFTimeInterval _syntheticTargetTimestamp;
    CFRunLoopTimerRef _midpointTimer;
    CFTimeInterval _pendingTickBTimestamp;
    CFTimeInterval _pendingTickBHalfDur;
    CFTimeInterval _pendingTickBDeadline;
    atomic_bool _inFlight;
    atomic_bool _invalidated;
    double _currentHz;
}
- (instancetype)initWithTarget:(id)target selector:(SEL)sel;
- (void)onRealDisplayLink:(CADisplayLink *)link;
- (void)setActive120Locked:(BOOL)want120;
- (CFRunLoopTimerRef)takeMidpointTimerLocked;
- (double)computeEffectiveHzLocked;
- (void)invokeUserTargetWithLink:(CADisplayLink *)link;
@end

static inline void disposeMidpointTimer(CFRunLoopTimerRef timer) {
    if (timer) {
        CFRunLoopTimerInvalidate(timer);
        CFRelease(timer);
    }
}

static IMP gOrigDL_preferredFPS = NULL;
static IMP gOrigDL_setPreferredFPS = NULL;
static IMP gOrigDL_preferredRange = NULL;
static IMP gOrigDL_setPreferredRange = NULL;
static IMP gOrigDL_frameInterval = NULL;
static IMP gOrigDL_setFrameInterval = NULL;
static IMP gOrigDL_setPaused = NULL;
static IMP gOrigDL_invalidate = NULL;
static IMP gOrigDL_timestamp = NULL;
static IMP gOrigDL_duration = NULL;
static IMP gOrigDL_targetTimestamp = NULL;

static _Thread_local int tDLHookDepth = 0;

static void midpointTimerCallback(CFRunLoopTimerRef timer, void *info) {
    SidecarDLState *state = (__bridge SidecarDLState *)info;
    if (!state) return;

    CFRunLoopTimerRef timerToDispose = NULL;
    os_unfair_lock_lock(&state->_lock);
    if (state->_midpointTimer == timer) {
        timerToDispose = state->_midpointTimer;
        state->_midpointTimer = NULL;
    }
    BOOL stillActive = (!atomic_load(&state->_invalidated) && !state->_paused && state->_active120);
    CFTimeInterval tickBTs = state->_pendingTickBTimestamp;
    CFTimeInterval tickBHalf = state->_pendingTickBHalfDur;
    CFTimeInterval tickBDeadline = state->_pendingTickBDeadline;
    os_unfair_lock_unlock(&state->_lock);

    disposeMidpointTimer(timerToDispose);

    CADisplayLink *link = state->_link;
    double now = CACurrentMediaTime();
    if (!stillActive || !link || now >= tickBDeadline) {
        return;
    }

    bool expected = false;
    if (!atomic_compare_exchange_strong(&state->_inFlight, &expected, true)) {
        if (gLoggingEnabled) atomic_fetch_add(&gInFlightDrops, 1);
        return;
    }

    @autoreleasepool {
        state->_syntheticTimestamp = tickBTs;
        state->_syntheticDuration = tickBHalf;
        state->_syntheticTargetTimestamp = tickBTs + tickBHalf;
        state->_inSyntheticTick = YES;

        if (gLoggingEnabled) {
            [gStatsLock lock];
            [gDisplayLinkTs addObject:@(now)];
            [gStatsLock unlock];
        }

        [state invokeUserTargetWithLink:link];

        state->_inSyntheticTick = NO;
        atomic_store(&state->_inFlight, false);
    }
}

@implementation SidecarDLState

- (instancetype)initWithTarget:(id)target selector:(SEL)sel {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _userTarget = target;
        _userSelector = sel;
        _preferredFPS = 0;
        _preferredRange = CAFrameRateRangeDefault;
        _rateSource = SidecarRateSourceNone;
        _frameInterval = 1;
        _paused = NO;
        _active120 = NO;
        _hasBaseOffset = NO;
        _baseOffset = 0.0;
        _inSyntheticTick = NO;
        _syntheticTimestamp = CACurrentMediaTime();
        _syntheticDuration = 1.0 / 120.0;
        _syntheticTargetTimestamp = _syntheticTimestamp + _syntheticDuration;
        _midpointTimer = NULL;
        _pendingTickBTimestamp = 0.0;
        _pendingTickBHalfDur = 1.0 / 120.0;
        _pendingTickBDeadline = 0.0;
        atomic_init(&_inFlight, false);
        atomic_init(&_invalidated, false);
        _currentHz = 120.0;
    }
    return self;
}

- (void)dealloc {
    os_unfair_lock_lock(&_lock);
    CFRunLoopTimerRef oldTimer = [self takeMidpointTimerLocked];
    if (_active120) {
        _active120 = NO;
        atomic_fetch_sub(&gActive120LinkCount, 1);
    }
    _userTarget = nil;
    os_unfair_lock_unlock(&_lock);
    disposeMidpointTimer(oldTimer);
}

- (void)setActive120Locked:(BOOL)want120 {
    if (want120 == _active120) return;
    _active120 = want120;
    if (want120) {
        atomic_fetch_add(&gActive120LinkCount, 1);
    } else {
        atomic_fetch_sub(&gActive120LinkCount, 1);
    }
}

- (CFRunLoopTimerRef)takeMidpointTimerLocked {
    CFRunLoopTimerRef oldTimer = _midpointTimer;
    _midpointTimer = NULL;
    return oldTimer;
}

- (double)computeEffectiveHzFromRangeLocked {
    if (_preferredRange.preferred > 0.0f) {
        return (double)_preferredRange.preferred;
    }
    if (_preferredRange.minimum > 60.0f) {
        return (double)(_preferredRange.maximum > 0.0f ? _preferredRange.maximum : _preferredRange.minimum);
    }
    if (_preferredRange.maximum > 0.0f) {
        if (_preferredRange.minimum > 0.0f && _preferredRange.minimum <= 60.0f) {
            return 60.0;
        }
        return (double)_preferredRange.maximum;
    }
    return 0.0;
}

- (double)computeEffectiveHzLocked {
    double hz = 0.0;
    switch (_rateSource) {
        case SidecarRateSourceFrameInterval:
            if (_frameInterval > 1) {
                hz = 120.0 / (double)_frameInterval;
            }
            break;
        case SidecarRateSourceRange:
            hz = [self computeEffectiveHzFromRangeLocked];
            if (hz <= 0.0 && _preferredFPS > 0) {
                hz = (double)_preferredFPS;
            }
            break;
        case SidecarRateSourceFPS:
            if (_preferredFPS > 0) {
                hz = (double)_preferredFPS;
            } else {
                hz = [self computeEffectiveHzFromRangeLocked];
            }
            break;
        case SidecarRateSourceNone:
        default:
            if (_preferredFPS > 0) {
                hz = (double)_preferredFPS;
            } else {
                hz = [self computeEffectiveHzFromRangeLocked];
            }
            break;
    }
    if (hz <= 0.0) {
        hz = (_frameInterval > 1) ? (120.0 / (double)_frameInterval) : 120.0;
    }
    if (hz < 15.0) hz = 15.0;
    if (hz > 120.0) hz = 120.0;
    return hz;
}

- (void)invokeUserTargetWithLink:(CADisplayLink *)link {
    os_unfair_lock_lock(&_lock);
    id tgt = _userTarget;
    SEL sel = _userSelector;
    os_unfair_lock_unlock(&_lock);
    if (!tgt || !sel) return;

    NSMethodSignature *sig = [tgt methodSignatureForSelector:sel];
    IMP imp = [tgt methodForSelector:sel];
    if (!imp || !sig) return;

    double r0 = gLoggingEnabled ? CACurrentMediaTime() : 0.0;
    if (sig.numberOfArguments <= 2) {
        ((void (*)(id, SEL))imp)(tgt, sel);
    } else {
        ((void (*)(id, SEL, id))imp)(tgt, sel, link);
    }
    if (gLoggingEnabled) {
        double repMs = (CACurrentMediaTime() - r0) * 1000.0;
        [gStatsLock lock];
        gRepaintSumMs += repMs;
        gRepaintCount++;
        if (repMs > gRepaintMaxMs) gRepaintMaxMs = repMs;
        [gStatsLock unlock];
    }
}

- (void)onRealDisplayLink:(CADisplayLink *)link {
    if (atomic_load(&_invalidated)) return;

    double nowA = CACurrentMediaTime();
    double realDur = gOrigDL_duration ? ((CFTimeInterval (*)(id, SEL))gOrigDL_duration)(link, @selector(duration)) : (1.0 / 60.0);
    double realTs = gOrigDL_timestamp ? ((CFTimeInterval (*)(id, SEL))gOrigDL_timestamp)(link, @selector(timestamp)) : nowA;

    BOOL is60HzDisplay = (realDur <= 0.001) ? YES : (realDur >= 0.014 && realDur <= 0.020);
    double effDur = (realDur >= 0.014 && realDur <= 0.020) ? realDur : (1.0 / 60.0);

    os_unfair_lock_lock(&_lock);
    CFRunLoopTimerRef oldTimer = [self takeMidpointTimerLocked];
    double effHz = [self computeEffectiveHzLocked];
    BOOL paused = _paused;
    BOOL run120 = (!atomic_load(&_invalidated) && !paused && effHz > 60.0 && is60HzDisplay);
    [self setActive120Locked:run120];
    double rawOffset = nowA - realTs;
    if (rawOffset >= 0.0 && rawOffset < (effDur * 0.75)) {
        if (!_hasBaseOffset) {
            _baseOffset = rawOffset;
            _hasBaseOffset = YES;
        } else if (rawOffset < _baseOffset) {
            _baseOffset += (rawOffset - _baseOffset) * 0.25;
        } else {
            _baseOffset += (rawOffset - _baseOffset) * 0.01;
        }
    }
    double baseOffset = _hasBaseOffset ? _baseOffset : 0.0;
    os_unfair_lock_unlock(&_lock);

    disposeMidpointTimer(oldTimer);

    if (paused) return;

    if (gLoggingEnabled) {
        [gStatsLock lock];
        gLastEffectiveHz = effHz;
        gLastBaseOffsetMs = baseOffset * 1000.0;
        [gStatsLock unlock];
    }

    if (!run120) {
        if (gLoggingEnabled) {
            [gStatsLock lock];
            [gDisplayLinkTs addObject:@(nowA)];
            [gStatsLock unlock];
        }
        [self invokeUserTargetWithLink:link];
        return;
    }

    // Phase-locked 120Hz on 60Hz display: Tick A on VSync, Tick B at realTs + baseOffset + halfDur
    advanceVSyncEpochIfNeeded(nowA, effDur);

    double halfDur = effDur * 0.5;
    bool expectedA = false;
    if (atomic_compare_exchange_strong(&_inFlight, &expectedA, true)) {
        _syntheticTimestamp = realTs;
        _syntheticDuration = halfDur;
        _syntheticTargetTimestamp = realTs + halfDur;
        _inSyntheticTick = YES;
        if (gLoggingEnabled) {
            [gStatsLock lock];
            [gDisplayLinkTs addObject:@(nowA)];
            [gStatsLock unlock];
        }
        [self invokeUserTargetWithLink:link];
        _inSyntheticTick = NO;
        atomic_store(&_inFlight, false);
    } else if (gLoggingEnabled) {
        atomic_fetch_add(&gInFlightDrops, 1);
    }

    double nowAfterA = CACurrentMediaTime();
    double anchorA = realTs + baseOffset;
    double targetFireMedia = anchorA + halfDur;
    double delaySec = targetFireMedia - nowAfterA;
    double deadline = anchorA + effDur * 0.85;
    if (delaySec <= 0.0005 || nowAfterA >= deadline) {
        return;
    }

    os_unfair_lock_lock(&_lock);
    if (atomic_load(&_invalidated) || _paused || !_active120) {
        os_unfair_lock_unlock(&_lock);
        return;
    }

    _pendingTickBTimestamp = realTs + halfDur;
    _pendingTickBHalfDur = halfDur;
    _pendingTickBDeadline = deadline;

    CFRunLoopTimerContext ctx = {0, (__bridge void *)self, CFRetain, CFRelease, NULL};
    CFAbsoluteTime fireDate = CFAbsoluteTimeGetCurrent() + delaySec;
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(kCFAllocatorDefault, fireDate, 0.0, 0, 0, midpointTimerCallback, &ctx);
    if (timer) {
        CFRunLoopTimerSetTolerance(timer, 0.0);
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRunLoopAddTimer(rl, timer, kCFRunLoopCommonModes);
        _midpointTimer = timer;
    }
    os_unfair_lock_unlock(&_lock);
}

@end

static void configureRealDisplayLinkHz(CADisplayLink *link, SidecarDLState *state, double effHz, NSInteger reqFPS, CAFrameRateRange reqRange, SidecarRateSource rateSource) {
    if (gLoggingEnabled) {
        os_unfair_lock_lock(&state->_lock);
        double prevHz = state->_currentHz;
        state->_currentHz = effHz;
        id tgt = state->_userTarget;
        os_unfair_lock_unlock(&state->_lock);
        if (fabs(effHz - prevHz) > 0.1) {
            writeLog([NSString stringWithFormat:@"DisplayLink target=%@ effectiveHz: %.1f -> %.1f (%s)",
                      tgt ? NSStringFromClass([tgt class]) : @"<nil>", prevHz, effHz,
                      effHz > 60.0 ? "VSYNC-PHASE-LOCKED-120" : "NATIVE-VSYNC"]);
        }
        [gStatsLock lock];
        gLastEffectiveHz = effHz;
        [gStatsLock unlock];
    }

    tDLHookDepth++;
    if (effHz <= 60.0) {
        if (rateSource == SidecarRateSourceRange) {
            if (gOrigDL_setPreferredFPS) {
                ((void (*)(id, SEL, NSInteger))gOrigDL_setPreferredFPS)(link, @selector(setPreferredFramesPerSecond:), 0);
            }
            if (gOrigDL_setPreferredRange) {
                ((void (*)(id, SEL, CAFrameRateRange))gOrigDL_setPreferredRange)(link, @selector(setPreferredFrameRateRange:), reqRange);
            }
        } else if (rateSource == SidecarRateSourceFrameInterval) {
            if (gOrigDL_setPreferredRange) {
                ((void (*)(id, SEL, CAFrameRateRange))gOrigDL_setPreferredRange)(link, @selector(setPreferredFrameRateRange:), CAFrameRateRangeDefault);
            }
            if (gOrigDL_setPreferredFPS) {
                ((void (*)(id, SEL, NSInteger))gOrigDL_setPreferredFPS)(link, @selector(setPreferredFramesPerSecond:), (NSInteger)llround(effHz));
            }
        } else {
            if (gOrigDL_setPreferredRange) {
                ((void (*)(id, SEL, CAFrameRateRange))gOrigDL_setPreferredRange)(link, @selector(setPreferredFrameRateRange:), CAFrameRateRangeDefault);
            }
            if (gOrigDL_setPreferredFPS) {
                ((void (*)(id, SEL, NSInteger))gOrigDL_setPreferredFPS)(link, @selector(setPreferredFramesPerSecond:), reqFPS);
            }
        }
    } else {
        if (gOrigDL_setPreferredFPS) {
            ((void (*)(id, SEL, NSInteger))gOrigDL_setPreferredFPS)(link, @selector(setPreferredFramesPerSecond:), 0);
        }
        if (gOrigDL_setPreferredRange) {
            ((void (*)(id, SEL, CAFrameRateRange))gOrigDL_setPreferredRange)(link, @selector(setPreferredFrameRateRange:), CAFrameRateRangeMake(60.0f, 120.0f, 120.0f));
        }
    }
    tDLHookDepth--;
}

// MARK: - Swizzled CADisplayLink Methods

static NSInteger swizzled_DL_preferredFPS(id self, SEL _cmd) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (st) {
        os_unfair_lock_lock(&st->_lock);
        NSInteger fps = st->_preferredFPS;
        os_unfair_lock_unlock(&st->_lock);
        return fps;
    }
    return gOrigDL_preferredFPS ? ((NSInteger (*)(id, SEL))gOrigDL_preferredFPS)(self, _cmd) : 0;
}

static void swizzled_DL_setPreferredFPS(id self, SEL _cmd, NSInteger fps) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (!st) {
        if (gOrigDL_setPreferredFPS) ((void (*)(id, SEL, NSInteger))gOrigDL_setPreferredFPS)(self, _cmd, fps);
        return;
    }
    CFRunLoopTimerRef oldTimer = NULL;
    os_unfair_lock_lock(&st->_lock);
    st->_preferredFPS = fps;
    st->_rateSource = SidecarRateSourceFPS;
    double effHz = [st computeEffectiveHzLocked];
    CAFrameRateRange reqRange = st->_preferredRange;
    if (effHz <= 60.0) {
        [st setActive120Locked:NO];
        oldTimer = [st takeMidpointTimerLocked];
    }
    os_unfair_lock_unlock(&st->_lock);
    disposeMidpointTimer(oldTimer);

    configureRealDisplayLinkHz((CADisplayLink *)self, st, effHz, fps, reqRange, SidecarRateSourceFPS);
}

static CAFrameRateRange swizzled_DL_preferredRange(id self, SEL _cmd) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (st) {
        os_unfair_lock_lock(&st->_lock);
        CAFrameRateRange r = st->_preferredRange;
        os_unfair_lock_unlock(&st->_lock);
        return r;
    }
    return gOrigDL_preferredRange ? ((CAFrameRateRange (*)(id, SEL))gOrigDL_preferredRange)(self, _cmd) : CAFrameRateRangeDefault;
}

static void swizzled_DL_setPreferredRange(id self, SEL _cmd, CAFrameRateRange range) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (!st) {
        if (gOrigDL_setPreferredRange) ((void (*)(id, SEL, CAFrameRateRange))gOrigDL_setPreferredRange)(self, _cmd, range);
        return;
    }
    CFRunLoopTimerRef oldTimer = NULL;
    os_unfair_lock_lock(&st->_lock);
    st->_preferredRange = range;
    st->_rateSource = SidecarRateSourceRange;
    double effHz = [st computeEffectiveHzLocked];
    NSInteger reqFPS = st->_preferredFPS;
    if (effHz <= 60.0) {
        [st setActive120Locked:NO];
        oldTimer = [st takeMidpointTimerLocked];
    }
    os_unfair_lock_unlock(&st->_lock);
    disposeMidpointTimer(oldTimer);

    configureRealDisplayLinkHz((CADisplayLink *)self, st, effHz, reqFPS, range, SidecarRateSourceRange);
}

static NSInteger swizzled_DL_frameInterval(id self, SEL _cmd) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (st) {
        os_unfair_lock_lock(&st->_lock);
        NSInteger fi = st->_frameInterval;
        os_unfair_lock_unlock(&st->_lock);
        return fi;
    }
    return gOrigDL_frameInterval ? ((NSInteger (*)(id, SEL))gOrigDL_frameInterval)(self, _cmd) : 1;
}

static void swizzled_DL_setFrameInterval(id self, SEL _cmd, NSInteger frameInterval) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (!st) {
        if (gOrigDL_setFrameInterval) ((void (*)(id, SEL, NSInteger))gOrigDL_setFrameInterval)(self, _cmd, frameInterval);
        return;
    }
    NSInteger clamped = frameInterval > 0 ? frameInterval : 1;
    CFRunLoopTimerRef oldTimer = NULL;
    os_unfair_lock_lock(&st->_lock);
    st->_frameInterval = clamped;
    st->_rateSource = SidecarRateSourceFrameInterval;
    double effHz = [st computeEffectiveHzLocked];
    NSInteger reqFPS = st->_preferredFPS;
    CAFrameRateRange reqRange = st->_preferredRange;
    if (effHz <= 60.0) {
        [st setActive120Locked:NO];
        oldTimer = [st takeMidpointTimerLocked];
    }
    os_unfair_lock_unlock(&st->_lock);
    disposeMidpointTimer(oldTimer);

    if (gOrigDL_setFrameInterval) {
        tDLHookDepth++;
        ((void (*)(id, SEL, NSInteger))gOrigDL_setFrameInterval)(self, _cmd, 1);
        tDLHookDepth--;
    }
    configureRealDisplayLinkHz((CADisplayLink *)self, st, effHz, reqFPS, reqRange, SidecarRateSourceFrameInterval);
}

static void swizzled_DL_setPaused(id self, SEL _cmd, BOOL paused) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (st) {
        CFRunLoopTimerRef oldTimer = NULL;
        os_unfair_lock_lock(&st->_lock);
        st->_paused = paused;
        if (paused) {
            [st setActive120Locked:NO];
            oldTimer = [st takeMidpointTimerLocked];
        }
        os_unfair_lock_unlock(&st->_lock);
        disposeMidpointTimer(oldTimer);
    }
    if (gOrigDL_setPaused) {
        tDLHookDepth++;
        ((void (*)(id, SEL, BOOL))gOrigDL_setPaused)(self, _cmd, paused);
        tDLHookDepth--;
    }
}

static void swizzled_DL_invalidate(id self, SEL _cmd) {
    SidecarDLState *st = (tDLHookDepth == 0) ? objc_getAssociatedObject(self, kDLStateKey) : nil;
    if (st) {
        bool already = atomic_exchange(&st->_invalidated, true);
        if (!already) {
            os_unfair_lock_lock(&st->_lock);
            CFRunLoopTimerRef oldTimer = [st takeMidpointTimerLocked];
            [st setActive120Locked:NO];
            st->_userTarget = nil;
            os_unfair_lock_unlock(&st->_lock);
            disposeMidpointTimer(oldTimer);
        }
    }
    if (gOrigDL_invalidate) {
        tDLHookDepth++;
        ((void (*)(id, SEL))gOrigDL_invalidate)(self, _cmd);
        tDLHookDepth--;
    }
}

static CFTimeInterval swizzled_DL_timestamp(id self, SEL _cmd) {
    SidecarDLState *st = objc_getAssociatedObject(self, kDLStateKey);
    if (st && st->_inSyntheticTick) {
        return st->_syntheticTimestamp;
    }
    return gOrigDL_timestamp ? ((CFTimeInterval (*)(id, SEL))gOrigDL_timestamp)(self, _cmd) : 0.0;
}

static CFTimeInterval swizzled_DL_duration(id self, SEL _cmd) {
    SidecarDLState *st = objc_getAssociatedObject(self, kDLStateKey);
    if (st && st->_inSyntheticTick) {
        return st->_syntheticDuration;
    }
    return gOrigDL_duration ? ((CFTimeInterval (*)(id, SEL))gOrigDL_duration)(self, _cmd) : (1.0 / 60.0);
}

static CFTimeInterval swizzled_DL_targetTimestamp(id self, SEL _cmd) {
    SidecarDLState *st = objc_getAssociatedObject(self, kDLStateKey);
    if (st && st->_inSyntheticTick) {
        return st->_syntheticTargetTimestamp;
    }
    return gOrigDL_targetTimestamp ? ((CFTimeInterval (*)(id, SEL))gOrigDL_targetTimestamp)(self, _cmd) : 0.0;
}

static void installDisplayLinkHooksOnce(Class dlCls) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!dlCls) return;
        gOrigDL_preferredFPS = replaceInstanceMethod(dlCls, @selector(preferredFramesPerSecond), (IMP)swizzled_DL_preferredFPS);
        gOrigDL_setPreferredFPS = replaceInstanceMethod(dlCls, @selector(setPreferredFramesPerSecond:), (IMP)swizzled_DL_setPreferredFPS);
        gOrigDL_preferredRange = replaceInstanceMethod(dlCls, @selector(preferredFrameRateRange), (IMP)swizzled_DL_preferredRange);
        gOrigDL_setPreferredRange = replaceInstanceMethod(dlCls, @selector(setPreferredFrameRateRange:), (IMP)swizzled_DL_setPreferredRange);
        gOrigDL_frameInterval = replaceInstanceMethod(dlCls, @selector(frameInterval), (IMP)swizzled_DL_frameInterval);
        gOrigDL_setFrameInterval = replaceInstanceMethod(dlCls, @selector(setFrameInterval:), (IMP)swizzled_DL_setFrameInterval);
        gOrigDL_setPaused = replaceInstanceMethod(dlCls, @selector(setPaused:), (IMP)swizzled_DL_setPaused);
        gOrigDL_invalidate = replaceInstanceMethod(dlCls, @selector(invalidate), (IMP)swizzled_DL_invalidate);
        gOrigDL_timestamp = replaceInstanceMethod(dlCls, @selector(timestamp), (IMP)swizzled_DL_timestamp);
        gOrigDL_duration = replaceInstanceMethod(dlCls, @selector(duration), (IMP)swizzled_DL_duration);
        gOrigDL_targetTimestamp = replaceInstanceMethod(dlCls, @selector(targetTimestamp), (IMP)swizzled_DL_targetTimestamp);

        if (gLoggingEnabled) {
            writeLog([NSString stringWithFormat:@"Hooked CADisplayLink(%@): setPFPS=%s setRange=%s setPaused=%s inv=%s ts=%s dur=%s",
                      NSStringFromClass(dlCls),
                      gOrigDL_setPreferredFPS ? "OK" : "NO",
                      gOrigDL_setPreferredRange ? "OK" : "NO",
                      gOrigDL_setPaused ? "OK" : "NO",
                      gOrigDL_invalidate ? "OK" : "NO",
                      gOrigDL_timestamp ? "OK" : "NO",
                      gOrigDL_duration ? "OK" : "NO"]);
        }
    });
}

// MARK: - CADisplayLink Creation Hooks

static BOOL shouldWrapTarget(id target, NSString **outBundlePath) {
    if (!target) {
        if (outBundlePath) *outBundlePath = @"<nil>";
        return NO;
    }
    NSBundle *targetBundle = [NSBundle bundleForClass:[target class]];
    NSString *targetPath = targetBundle.bundlePath ?: @"<nil>";
    NSString *mainPath = [NSBundle mainBundle].bundlePath ?: @"";
    if (outBundlePath) *outBundlePath = targetPath;
    if (mainPath.length == 0 || ![targetPath hasPrefix:mainPath]) return NO;

    NSString *clsName = NSStringFromClass([target class]);
    if ([clsName containsString:@"FrameMonitor"] || [clsName hasPrefix:@"RMThread"]) {
        return NO;
    }
    return YES;
}

static IMP gOrigCADisplayLinkCreate = NULL;
static IMP gOrigUIScreenDisplayLinkCreate = NULL;

static id makeOrWrapDisplayLink(id self, SEL _cmd, id target, SEL sel, IMP origIMP, NSString *apiName) {
    NSString *clsName = target ? NSStringFromClass([target class]) : @"<nil>";
    NSString *selName = sel ? NSStringFromSelector(sel) : @"<nil>";
    NSString *bundlePath = nil;
    BOOL wrap = shouldWrapTarget(target, &bundlePath);
    if (gLoggingEnabled) {
        writeLog([NSString stringWithFormat:@"%@ target=%@ sel=%@ bundle=%@ wrapped=%@",
                  apiName, clsName, selName, bundlePath, wrap ? @"YES" : @"NO"]);
    }
    if (!wrap || !origIMP) {
        return origIMP ? ((id (*)(id, SEL, id, SEL))origIMP)(self, _cmd, target, sel) : nil;
    }

    SidecarDLState *state = [[SidecarDLState alloc] initWithTarget:target selector:sel];
    CADisplayLink *realLink = ((id (*)(id, SEL, id, SEL))origIMP)(self, _cmd, state, @selector(onRealDisplayLink:));
    if (!realLink) return nil;

    installDisplayLinkHooksOnce([realLink class]);

    state->_link = realLink;
    objc_setAssociatedObject(realLink, kDLStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (gOrigDL_setPreferredRange) {
        tDLHookDepth++;
        ((void (*)(id, SEL, CAFrameRateRange))gOrigDL_setPreferredRange)(realLink, @selector(setPreferredFrameRateRange:), CAFrameRateRangeMake(60.0f, 120.0f, 120.0f));
        tDLHookDepth--;
    }

    if (gLoggingEnabled) {
        [gStatsLock lock];
        [gActiveTargets addObject:[NSString stringWithFormat:@"%@.%@", clsName, selName]];
        gLastEffectiveHz = 120.0;
        [gStatsLock unlock];
    }

    return realLink;
}

static id swizzled_CADisplayLink_create(id self, SEL _cmd, id target, SEL sel) {
    return makeOrWrapDisplayLink(self, _cmd, target, sel, gOrigCADisplayLinkCreate, @"+[CADisplayLink displayLinkWithTarget:selector:]");
}

static id swizzled_UIScreen_displayLinkCreate(id self, SEL _cmd, id target, SEL sel) {
    return makeOrWrapDisplayLink(self, _cmd, target, sel, gOrigUIScreenDisplayLinkCreate, @"-[UIScreen displayLinkWithTarget:selector:]");
}

// MARK: - Swizzle Installer

static IMP replaceInstanceMethod(Class cls, SEL sel, IMP newImp) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    IMP cur = method_getImplementation(m);
    if (cur == newImp) return cur;
    return method_setImplementation(m, newImp);
}

static IMP replaceClassMethod(Class cls, SEL sel, IMP newImp) {
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NULL;
    IMP cur = method_getImplementation(m);
    if (cur == newImp) return cur;
    return method_setImplementation(m, newImp);
}

static dispatch_source_t gReporterTimer = NULL;

__attribute__((constructor))
static void sidecar_120hz_init(void) {
    gTagSkip = @(0);
    gTagPresent = @(1);
    gTagPresented = @(2);
    gTagSkipped = @(-1);

    const char *logEnv = getenv("SIDECAR_120HZ_LOG");
    gLoggingEnabled = (logEnv && strcmp(logEnv, "1") == 0);

    if (gLoggingEnabled) {
        gLogQueue = dispatch_queue_create("sidecar.120hz.log", DISPATCH_QUEUE_SERIAL);
        gStatsLock = [[NSLock alloc] init];
        gDisplayLinkTs = [NSMutableArray array];
        gMetalTs = [NSMutableArray array];
        gActiveTargets = [NSMutableSet set];

        gLogFile = fopen("/tmp/sidecar_120hz.log", "w");
        NSString *logPath = @"/tmp/sidecar_120hz.log";
        if (!gLogFile) {
            logPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"sidecar_120hz.log"];
            gLogFile = fopen([logPath UTF8String], "w");
        }
        if (gLogFile) setbuf(gLogFile, NULL);

        NSProcessInfo *pi = [NSProcessInfo processInfo];
        writeLog([NSString stringWithFormat:@"sidecar_120hz initialized pid=%d process=%@ bundle=%@ log=%@",
                  pi.processIdentifier, pi.processName, [NSBundle mainBundle].bundleIdentifier ?: @"<nil>", logPath]);
    }

    // 1. 120Hz Screen capability
    gOrigUIScreenMaxFPS = replaceInstanceMethod([UIScreen class], @selector(maximumFramesPerSecond), (IMP)swizzled_UIScreen_maxFPS);
    Class nsScreenCls = NSClassFromString(@"NSScreen");
    if (nsScreenCls && [nsScreenCls instancesRespondToSelector:@selector(maximumFramesPerSecond)]) {
        gOrigNSScreenMaxFPS = replaceInstanceMethod(nsScreenCls, @selector(maximumFramesPerSecond), (IMP)swizzled_NSScreen_maxFPS);
    }

    // 2. Targeted CAMetalLayer VSync bypass & epoch tagging
    Class metalLayerCls = [CAMetalLayer class];
    SEL setSyncSel = NSSelectorFromString(@"setDisplaySyncEnabled:");
    gOrigMetalSetDisplaySyncEnabled = replaceInstanceMethod(metalLayerCls, setSyncSel, (IMP)swizzled_Metal_setDisplaySyncEnabled);
    gOrigMetalNextDrawable = replaceInstanceMethod(metalLayerCls, @selector(nextDrawable), (IMP)swizzled_Metal_nextDrawable);

    // 3. Real CADisplayLink + CFRunLoopTimer midpoint hooks
    gOrigCADisplayLinkCreate = replaceClassMethod([CADisplayLink class], @selector(displayLinkWithTarget:selector:), (IMP)swizzled_CADisplayLink_create);
    gOrigUIScreenDisplayLinkCreate = replaceInstanceMethod([UIScreen class], @selector(displayLinkWithTarget:selector:), (IMP)swizzled_UIScreen_displayLinkCreate);

    if (gLoggingEnabled) {
        writeLog([NSString stringWithFormat:@"Hooks: UIScreen.maxFPS=%s NSScreen.maxFPS=%s Metal=%s/%s DL=%s/%s",
                  gOrigUIScreenMaxFPS ? "OK" : "NO",
                  gOrigNSScreenMaxFPS ? "OK" : "NO",
                  gOrigMetalSetDisplaySyncEnabled ? "OK" : "NO",
                  gOrigMetalNextDrawable ? "OK" : "NO",
                  gOrigCADisplayLinkCreate ? "OK" : "NO",
                  gOrigUIScreenDisplayLinkCreate ? "OK" : "NO"]);

        dispatch_queue_t repQueue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        gReporterTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, repQueue);
        dispatch_source_set_timer(gReporterTimer, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), 3 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(gReporterTimer, ^{
            [gStatsLock lock];
            NSArray *dlCopy = [gDisplayLinkTs copy];
            [gDisplayLinkTs removeAllObjects];
            NSArray *mtCopy = [gMetalTs copy];
            [gMetalTs removeAllObjects];
            uint64_t drops = atomic_exchange(&gInFlightDrops, 0);
            uint64_t presented = atomic_exchange(&gPresentedCount, 0);
            uint64_t skipped = atomic_exchange(&gSkippedPresentCount, 0);
            double waitAvg = gNextDrawableWaitCount > 0 ? (gNextDrawableWaitSumMs / (double)gNextDrawableWaitCount) : 0.0;
            double waitMax = gNextDrawableWaitMaxMs;
            gNextDrawableWaitSumMs = 0.0; gNextDrawableWaitMaxMs = 0.0; gNextDrawableWaitCount = 0;
            double repAvg = gRepaintCount > 0 ? (gRepaintSumMs / (double)gRepaintCount) : 0.0;
            double repMax = gRepaintMaxMs;
            gRepaintSumMs = 0.0; gRepaintMaxMs = 0.0; gRepaintCount = 0;
            CGSize dSize = gLastDrawableSize;
            int syncState = gLastDisplaySync;
            double effHz = gLastEffectiveHz;
            double baseOffMs = gLastBaseOffsetMs;
            NSString *targetsStr = gActiveTargets.count > 0 ? [[gActiveTargets allObjects] componentsJoinedByString:@","] : @"none";
            [gStatsLock unlock];

            if (dlCopy.count > 0 || mtCopy.count > 0) {
                NSString *dlStr = computeWindowStats(@"[DISPLAYLINK]", dlCopy);
                NSString *mtStr = computeWindowStats(@"[METAL]", mtCopy);
                writeLog([NSString stringWithFormat:@"%@ effHz=%.0f baseOff=%.2fms active120=%d drops=%llu repaintAvg=%.2fms repaintMax=%.2fms targets=[%@]",
                          dlStr, effHz, baseOffMs, atomic_load(&gActive120LinkCount), drops, repAvg, repMax, targetsStr]);
                writeLog([NSString stringWithFormat:@"%@ drawable=%.0fx%.0f displaySync=%d nextWaitAvg=%.2fms nextWaitMax=%.2fms presented=%llu skipped=%llu",
                          mtStr, dSize.width, dSize.height, syncState, waitAvg, waitMax, presented, skipped]);
            }
        });
        dispatch_resume(gReporterTimer);
    }
}
