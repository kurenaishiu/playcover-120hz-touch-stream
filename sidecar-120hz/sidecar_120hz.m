#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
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
static atomic_uint_fast64_t gPresentCounter = 0;
static atomic_uint_fast64_t gPresentedCount = 0;
static atomic_uint_fast64_t gSkippedPresentCount = 0;
static atomic_bool gIs120Mode = false;

static double gNextDrawableWaitSumMs = 0.0;
static double gNextDrawableWaitMaxMs = 0.0;
static NSUInteger gNextDrawableWaitCount = 0;
static double gRepaintSumMs = 0.0;
static double gRepaintMaxMs = 0.0;
static NSUInteger gRepaintCount = 0;

static CGSize gLastDrawableSize = {0, 0};
static int gLastDisplaySync = -1;
static double gLastEffectiveHz = 0.0;
static NSMutableSet<NSString *> *gActiveTargets = nil;

static IMP replaceInstanceMethod(Class cls, SEL sel, IMP newImp);
static IMP replaceClassMethod(Class cls, SEL sel, IMP newImp);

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

// MARK: - Metal VSync Bypass & 2:1 Presentation Decimation

static IMP gOrigMetalSetDisplaySyncEnabled = NULL;
static void swizzled_Metal_setDisplaySyncEnabled(id self, SEL _cmd, BOOL enabled) {
    (void)enabled;
    if (gOrigMetalSetDisplaySyncEnabled) {
        ((void (*)(id, SEL, BOOL))gOrigMetalSetDisplaySyncEnabled)(self, _cmd, NO);
    }
    if (gLoggingEnabled) {
        [gStatsLock lock];
        gLastDisplaySync = 0;
        [gStatsLock unlock];
    }
}

static IMP gOrigCB_presentDrawable = NULL;
static IMP gOrigCB_presentAfterMin = NULL;
static IMP gOrigCB_presentAtTime = NULL;
__weak static CAMetalLayer *gGameMetalLayer = nil;

static BOOL isGameDrawable(id drawable) {
    CAMetalLayer *gameLayer = gGameMetalLayer;
    if (!drawable || !gameLayer) return NO;
    if (![drawable respondsToSelector:@selector(layer)]) return NO;
    return ((id (*)(id, SEL))objc_msgSend)(drawable, @selector(layer)) == gameLayer;
}

static BOOL shouldPresent120Decimated(id drawable) {
    if (!isGameDrawable(drawable) || !atomic_load(&gIs120Mode)) {
        if (gLoggingEnabled) atomic_fetch_add(&gPresentedCount, 1);
        return YES;
    }
    uint64_t cnt = atomic_fetch_add(&gPresentCounter, 1) + 1;
    BOOL doPresent = ((cnt & 1ULL) == 1ULL);
    if (gLoggingEnabled) {
        if (doPresent) {
            atomic_fetch_add(&gPresentedCount, 1);
        } else {
            atomic_fetch_add(&gSkippedPresentCount, 1);
        }
    }
    return doPresent;
}

static void swizzled_CB_presentDrawable(id self, SEL _cmd, id<MTLDrawable> drawable) {
    if (!shouldPresent120Decimated(drawable)) return;
    if (gOrigCB_presentDrawable) {
        ((void (*)(id, SEL, id))gOrigCB_presentDrawable)(self, _cmd, drawable);
    }
}

static void swizzled_CB_presentDrawableAfterMin(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval duration) {
    if (!isGameDrawable(drawable) || !atomic_load(&gIs120Mode)) {
        if (gLoggingEnabled) atomic_fetch_add(&gPresentedCount, 1);
        if (gOrigCB_presentAfterMin) {
            ((void (*)(id, SEL, id, CFTimeInterval))gOrigCB_presentAfterMin)(self, _cmd, drawable, duration);
        } else if (gOrigCB_presentDrawable) {
            ((void (*)(id, SEL, id))gOrigCB_presentDrawable)(self, @selector(presentDrawable:), drawable);
        }
        return;
    }
    if (!shouldPresent120Decimated(drawable)) return;
    if (gOrigCB_presentDrawable) {
        ((void (*)(id, SEL, id))gOrigCB_presentDrawable)(self, @selector(presentDrawable:), drawable);
    } else if (gOrigCB_presentAfterMin) {
        ((void (*)(id, SEL, id, CFTimeInterval))gOrigCB_presentAfterMin)(self, _cmd, drawable, duration);
    }
}

static void swizzled_CB_presentDrawableAtTime(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval presentationTime) {
    if (!isGameDrawable(drawable) || !atomic_load(&gIs120Mode)) {
        if (gLoggingEnabled) atomic_fetch_add(&gPresentedCount, 1);
        if (gOrigCB_presentAtTime) {
            ((void (*)(id, SEL, id, CFTimeInterval))gOrigCB_presentAtTime)(self, _cmd, drawable, presentationTime);
        } else if (gOrigCB_presentDrawable) {
            ((void (*)(id, SEL, id))gOrigCB_presentDrawable)(self, @selector(presentDrawable:), drawable);
        }
        return;
    }
    if (!shouldPresent120Decimated(drawable)) return;
    if (gOrigCB_presentDrawable) {
        ((void (*)(id, SEL, id))gOrigCB_presentDrawable)(self, @selector(presentDrawable:), drawable);
    } else if (gOrigCB_presentAtTime) {
        ((void (*)(id, SEL, id, CFTimeInterval))gOrigCB_presentAtTime)(self, _cmd, drawable, presentationTime);
    }
}

static IMP gOrigMetalNextDrawable = NULL;
static id swizzled_Metal_nextDrawable(id self, SEL _cmd) {
    CAMetalLayer *layerSelf = (CAMetalLayer *)self;
    CGSize preSz = layerSelf.drawableSize;
    if (preSz.width >= 600.0 && preSz.height >= 400.0) {
        gGameMetalLayer = layerSelf;
    }

    SEL setSyncSel = NSSelectorFromString(@"setDisplaySyncEnabled:");
    SEL getSyncSel = NSSelectorFromString(@"displaySyncEnabled");
    if ([self respondsToSelector:getSyncSel] && [self respondsToSelector:setSyncSel]) {
        BOOL cur = ((BOOL (*)(id, SEL))objc_msgSend)(self, getSyncSel);
        if (cur) {
            if (gOrigMetalSetDisplaySyncEnabled) {
                ((void (*)(id, SEL, BOOL))gOrigMetalSetDisplaySyncEnabled)(self, setSyncSel, NO);
            } else {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(self, setSyncSel, NO);
            }
        }
        if (gLoggingEnabled) {
            [gStatsLock lock];
            gLastDisplaySync = ((BOOL (*)(id, SEL))objc_msgSend)(self, getSyncSel) ? 1 : 0;
            [gStatsLock unlock];
        }
    }

    double t0 = gLoggingEnabled ? CACurrentMediaTime() : 0.0;
    id drawable = gOrigMetalNextDrawable ? ((id (*)(id, SEL))gOrigMetalNextDrawable)(self, _cmd) : nil;
    double now = gLoggingEnabled ? CACurrentMediaTime() : 0.0;

    if (drawable) {
        static dispatch_once_t drawHookOnce;
        dispatch_once(&drawHookOnce, ^{
            id<MTLDevice> dev = layerSelf.device ?: MTLCreateSystemDefaultDevice();
            id<MTLCommandQueue> q = dev ? [dev newCommandQueue] : nil;
            id<MTLCommandBuffer> cb = q ? [q commandBuffer] : nil;
            Class cbCls = cb ? [cb class] : Nil;
            if (cbCls) {
                gOrigCB_presentDrawable = replaceInstanceMethod(cbCls, @selector(presentDrawable:), (IMP)swizzled_CB_presentDrawable);
                gOrigCB_presentAfterMin = replaceInstanceMethod(cbCls, @selector(presentDrawable:afterMinimumDuration:), (IMP)swizzled_CB_presentDrawableAfterMin);
                gOrigCB_presentAtTime = replaceInstanceMethod(cbCls, @selector(presentDrawable:atTime:), (IMP)swizzled_CB_presentDrawableAtTime);
            }
            writeLog([NSString stringWithFormat:@"Lazy hooked MTLCommandBuffer(%@) present=%s afterMin=%s atTime=%s",
                      cbCls ? NSStringFromClass(cbCls) : @"<nil>",
                      gOrigCB_presentDrawable ? "OK" : "NO",
                      gOrigCB_presentAfterMin ? "OK" : "NO",
                      gOrigCB_presentAtTime ? "OK" : "NO"]);
        });
    }

    CGSize sz = layerSelf.drawableSize;
    if (sz.width >= 600.0 && sz.height >= 400.0) {
        gGameMetalLayer = layerSelf;
    }

    if (gLoggingEnabled) {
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

// MARK: - Hybrid CADisplayLink Proxy (Native <= 60Hz, Timer 120Hz)

@class Sidecar120DisplayLink;

@interface SidecarDLTrampoline : NSObject
@property (nonatomic, weak) Sidecar120DisplayLink *owner;
- (void)onRealDisplayLink:(CADisplayLink *)link;
@end

@interface Sidecar120DisplayLink : NSObject
@property (nonatomic, strong) id target;
@property (nonatomic, assign) SEL selector;
@property (nonatomic, assign) CFTimeInterval timestamp;
@property (nonatomic, assign) CFTimeInterval targetTimestamp;
@property (nonatomic, assign) CFTimeInterval duration;
@property (nonatomic, assign, getter=isPaused) BOOL paused;
@property (nonatomic, assign) NSInteger preferredFramesPerSecond;
@property (nonatomic, assign) CAFrameRateRange preferredFrameRateRange;
@property (nonatomic, assign) NSInteger frameInterval;
- (instancetype)initWithTarget:(id)target
                      selector:(SEL)sel
                 origCreateIMP:(IMP)origCreateIMP
                     createObj:(id)createObj
                     createSel:(SEL)createSel;
- (void)handleNativeTick:(CADisplayLink *)link;
@end

@implementation SidecarDLTrampoline
- (void)onRealDisplayLink:(CADisplayLink *)link {
    [self.owner handleNativeTick:link];
}
@end

@implementation Sidecar120DisplayLink {
    NSLock *_lock;
    NSMutableSet<NSString *> *_modes;
    CFRunLoopRef _runLoop;
    dispatch_queue_t _timerQueue;
    dispatch_source_t _timer;
    SidecarDLTrampoline *_trampoline;
    CADisplayLink *_realLink;
    atomic_bool _inFlight;
    atomic_bool _invalidated;
    double _currentHz;
}

- (instancetype)initWithTarget:(id)target
                      selector:(SEL)sel
                 origCreateIMP:(IMP)origCreateIMP
                     createObj:(id)createObj
                     createSel:(SEL)createSel {
    self = [super init];
    if (self) {
        _target = target;
        _selector = sel;
        _lock = [[NSLock alloc] init];
        _modes = [NSMutableSet set];
        _frameInterval = 1;
        _preferredFramesPerSecond = 0;
        _preferredFrameRateRange = CAFrameRateRangeDefault;
        _paused = NO;
        _currentHz = 120.0;
        _timestamp = CACurrentMediaTime();
        _duration = 1.0 / 120.0;
        _targetTimestamp = _timestamp + _duration;
        atomic_init(&_inFlight, false);
        atomic_init(&_invalidated, false);

        _trampoline = [[SidecarDLTrampoline alloc] init];
        _trampoline.owner = self;
        if (origCreateIMP) {
            _realLink = ((id (*)(id, SEL, id, SEL))origCreateIMP)(createObj, createSel, _trampoline, @selector(onRealDisplayLink:));
            _realLink.paused = YES;
        }

        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _timerQueue = dispatch_queue_create("sidecar.120hz.displaylink", attr);
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
    [_lock lock];
    if (_runLoop) {
        CFRelease(_runLoop);
        _runLoop = NULL;
    }
    [_lock unlock];
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == [CADisplayLink class] || [super isKindOfClass:aClass]) {
        return YES;
    }
    return NO;
}

- (double)computeEffectiveHz {
    double hz = 120.0;
    if (_preferredFramesPerSecond > 0) {
        hz = (double)_preferredFramesPerSecond;
    } else if (_preferredFrameRateRange.preferred > 0.0f) {
        hz = (double)_preferredFrameRateRange.preferred;
    } else if (_preferredFrameRateRange.maximum > 0.0f) {
        hz = (double)_preferredFrameRateRange.maximum;
    } else if (_frameInterval > 1) {
        hz = 120.0 / (double)_frameInterval;
    }
    if (hz < 15.0) hz = 15.0;
    if (hz > 120.0) hz = 120.0;
    return hz;
}

- (void)invokeTarget {
    id tgt = _target;
    SEL sel = _selector;
    if (!tgt || !sel) return;
    NSMethodSignature *sig = [tgt methodSignatureForSelector:sel];
    IMP imp = [tgt methodForSelector:sel];
    if (!imp || !sig) return;

    double r0 = gLoggingEnabled ? CACurrentMediaTime() : 0.0;
    if (sig.numberOfArguments <= 2) {
        ((void (*)(id, SEL))imp)(tgt, sel);
    } else {
        ((void (*)(id, SEL, id))imp)(tgt, sel, self);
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

- (void)handleNativeTick:(CADisplayLink *)link {
    if (atomic_load(&_invalidated) || _paused || _currentHz > 60.0) return;
    _timestamp = link.timestamp;
    _targetTimestamp = link.targetTimestamp;
    _duration = link.duration;
    if (gLoggingEnabled) {
        [gStatsLock lock];
        [gDisplayLinkTs addObject:@(_timestamp)];
        [gStatsLock unlock];
    }
    [self invokeTarget];
}

- (void)stopTimerLocked {
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
}

- (void)startTimerLocked {
    if (_timer || !_runLoop || _modes.count == 0 || atomic_load(&_invalidated)) return;
    uint64_t intervalNs = (uint64_t)llround(1000000000.0 / _currentHz);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _timerQueue);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, intervalNs, 500000ULL);

    __weak Sidecar120DisplayLink *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        Sidecar120DisplayLink *strongSelf = weakSelf;
        if (!strongSelf || atomic_load(&strongSelf->_invalidated)) return;
        if (strongSelf.isPaused || !atomic_load(&gIs120Mode)) return;

        bool expected = false;
        if (!atomic_compare_exchange_strong(&strongSelf->_inFlight, &expected, true)) {
            if (gLoggingEnabled) atomic_fetch_add(&gInFlightDrops, 1);
            return;
        }

        [strongSelf->_lock lock];
        CFRunLoopRef rl = strongSelf->_runLoop;
        NSString *mode = nil;
        if ([strongSelf->_modes containsObject:(NSString *)kCFRunLoopCommonModes]) {
            mode = (NSString *)kCFRunLoopCommonModes;
        } else {
            mode = [strongSelf->_modes anyObject];
        }
        if (rl) CFRetain(rl);
        [strongSelf->_lock unlock];

        if (!rl || !mode) {
            if (rl) CFRelease(rl);
            atomic_store(&strongSelf->_inFlight, false);
            return;
        }

        CFRunLoopPerformBlock(rl, (__bridge CFStringRef)mode, ^{
            @autoreleasepool {
                if (!atomic_load(&strongSelf->_invalidated) && !strongSelf.isPaused && atomic_load(&gIs120Mode)) {
                    double now = CACurrentMediaTime();
                    strongSelf.timestamp = now;
                    double dur = strongSelf.duration > 0 ? strongSelf.duration : (1.0 / 120.0);
                    strongSelf.targetTimestamp = now + dur;
                    if (gLoggingEnabled) {
                        [gStatsLock lock];
                        [gDisplayLinkTs addObject:@(now)];
                        [gStatsLock unlock];
                    }
                    [strongSelf invokeTarget];
                }
                atomic_store(&strongSelf->_inFlight, false);
            }
        });
        CFRunLoopWakeUp(rl);
        CFRelease(rl);
    });

    _timer = timer;
    dispatch_resume(timer);
}

- (void)applyModeLocked {
    if (atomic_load(&_invalidated)) return;
    double hz = [self computeEffectiveHz];
    if (gLoggingEnabled && fabs(hz - _currentHz) > 0.1) {
        writeLog([NSString stringWithFormat:@"DisplayLink target=%@ effectiveHz: %.1f -> %.1f (%s)",
                  NSStringFromClass([_target class]), _currentHz, hz, hz > 60.0 ? "120HZ-TIMER" : "NATIVE-VSYNC"]);
    }
    _currentHz = hz;
    _duration = 1.0 / hz;

    if (gLoggingEnabled) {
        [gStatsLock lock];
        gLastEffectiveHz = hz;
        [gStatsLock unlock];
    }

    if (hz <= 60.0 && _realLink) {
        atomic_store(&gIs120Mode, false);
        [self stopTimerLocked];
        _realLink.preferredFramesPerSecond = _preferredFramesPerSecond;
        _realLink.preferredFrameRateRange = _preferredFrameRateRange;
        _realLink.paused = _paused;
    } else {
        atomic_store(&gIs120Mode, true);
        if (_realLink) {
            _realLink.paused = YES;
        }
        if (_timer) {
            uint64_t intervalNs = (uint64_t)llround(1000000000.0 / hz);
            dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, intervalNs, 500000ULL);
        } else {
            [self startTimerLocked];
        }
    }
}

- (void)setPaused:(BOOL)paused {
    [_lock lock];
    _paused = paused;
    if (_currentHz <= 60.0 && _realLink) {
        _realLink.paused = paused;
    }
    [_lock unlock];
}

- (void)setPreferredFramesPerSecond:(NSInteger)preferredFramesPerSecond {
    [_lock lock];
    _preferredFramesPerSecond = preferredFramesPerSecond;
    [self applyModeLocked];
    [_lock unlock];
}

- (void)setPreferredFrameRateRange:(CAFrameRateRange)preferredFrameRateRange {
    [_lock lock];
    _preferredFrameRateRange = preferredFrameRateRange;
    [self applyModeLocked];
    [_lock unlock];
}

- (void)setFrameInterval:(NSInteger)frameInterval {
    [_lock lock];
    _frameInterval = frameInterval > 0 ? frameInterval : 1;
    [self applyModeLocked];
    [_lock unlock];
}

- (void)addToRunLoop:(NSRunLoop *)runloop forMode:(NSRunLoopMode)mode {
    if (!runloop || !mode || atomic_load(&_invalidated)) return;
    [_lock lock];
    CFRunLoopRef cfRL = [runloop getCFRunLoop];
    if (_runLoop != cfRL) {
        if (_runLoop) CFRelease(_runLoop);
        _runLoop = cfRL;
        if (_runLoop) CFRetain(_runLoop);
    }
    [_modes addObject:mode];
    if (_realLink) {
        [_realLink addToRunLoop:runloop forMode:mode];
    }
    [self applyModeLocked];
    [_lock unlock];
}

- (void)removeFromRunLoop:(NSRunLoop *)runloop forMode:(NSRunLoopMode)mode {
    if (!runloop || !mode) return;
    [_lock lock];
    [_modes removeObject:mode];
    if (_realLink) {
        [_realLink removeFromRunLoop:runloop forMode:mode];
    }
    if (_modes.count == 0) {
        [self stopTimerLocked];
    }
    [_lock unlock];
}

- (void)invalidate {
    bool already = atomic_exchange(&_invalidated, true);
    if (already) return;
    [_lock lock];
    [self stopTimerLocked];
    if (_realLink) {
        [_realLink invalidate];
        _realLink = nil;
    }
    _trampoline.owner = nil;
    _trampoline = nil;
    [_modes removeAllObjects];
    _target = nil;
    [_lock unlock];
}

@end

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
    if (mainPath.length == 0) return NO;
    return [targetPath hasPrefix:mainPath];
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
    if (!wrap) {
        return origIMP ? ((id (*)(id, SEL, id, SEL))origIMP)(self, _cmd, target, sel) : nil;
    }
    if (gLoggingEnabled) {
        [gStatsLock lock];
        [gActiveTargets addObject:[NSString stringWithFormat:@"%@.%@", clsName, selName]];
        gLastEffectiveHz = 120.0;
        [gStatsLock unlock];
    }
    return [[Sidecar120DisplayLink alloc] initWithTarget:target
                                                selector:sel
                                           origCreateIMP:origIMP
                                               createObj:self
                                               createSel:_cmd];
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
    return method_setImplementation(m, newImp);
}

static IMP replaceClassMethod(Class cls, SEL sel, IMP newImp) {
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NULL;
    return method_setImplementation(m, newImp);
}

static dispatch_source_t gReporterTimer = NULL;

__attribute__((constructor))
static void sidecar_120hz_init(void) {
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

    // 2. Disable CAMetalLayer 60Hz VSync (MTLCommandBuffer hooked lazily on first nextDrawable)
    Class metalLayerCls = [CAMetalLayer class];
    SEL setSyncSel = NSSelectorFromString(@"setDisplaySyncEnabled:");
    gOrigMetalSetDisplaySyncEnabled = replaceInstanceMethod(metalLayerCls, setSyncSel, (IMP)swizzled_Metal_setDisplaySyncEnabled);
    gOrigMetalNextDrawable = replaceInstanceMethod(metalLayerCls, @selector(nextDrawable), (IMP)swizzled_Metal_nextDrawable);

    // 3. Hybrid CADisplayLink creation hooks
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
            NSString *targetsStr = gActiveTargets.count > 0 ? [[gActiveTargets allObjects] componentsJoinedByString:@","] : @"none";
            [gStatsLock unlock];

            if (dlCopy.count > 0 || mtCopy.count > 0) {
                NSString *dlStr = computeWindowStats(@"[DISPLAYLINK]", dlCopy);
                NSString *mtStr = computeWindowStats(@"[METAL]", mtCopy);
                writeLog([NSString stringWithFormat:@"%@ effHz=%.0f drops=%llu repaintAvg=%.2fms repaintMax=%.2fms targets=[%@]",
                          dlStr, effHz, drops, repAvg, repMax, targetsStr]);
                writeLog([NSString stringWithFormat:@"%@ drawable=%.0fx%.0f displaySync=%d nextWaitAvg=%.2fms nextWaitMax=%.2fms presented=%llu skipped=%llu",
                          mtStr, dSize.width, dSize.height, syncState, waitAvg, waitMax, presented, skipped]);
            }
        });
        dispatch_resume(gReporterTimer);
    }
}
