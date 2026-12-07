#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <notify.h>
#include <signal.h>
#include <unistd.h>

typedef void (*BKSHIDSetBacklightFn)(float factor, float duration);
typedef void (^IPFSceneUpdateBlock)(id);
typedef id (^IPFSceneTransitionBlock)(id);

@protocol IPFPrivateHelpers
@optional
- (NSString *)identifier;
- (NSString *)applicationID;
- (void)setForeground:(BOOL)foreground;
- (void)setOccluded:(BOOL)occluded;
- (void)setUnderLock:(BOOL)underLock;
- (void)setDeactivationReasons:(NSUInteger)reasons;
@end

@interface FBScene : NSObject
- (NSString *)identifier;
@end

@interface BKSProcessAssertion : NSObject
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier flags:(unsigned int)flags reason:(unsigned int)reason name:(NSString *)name withHandler:(void (^)(BOOL acquired))handler;
- (BOOL)valid;
- (void)invalidate;
@end

@interface RBSProcessIdentifier : NSObject
+ (instancetype)identifierWithPid:(pid_t)pid;
@end

@interface RBSProcessIdentity : NSObject
+ (instancetype)identityForEmbeddedApplicationIdentifier:(NSString *)appIdentifier;
@end

@interface RBSTarget : NSObject
+ (instancetype)targetWithPid:(pid_t)pid;
+ (instancetype)targetWithProcessIdentifier:(id)identifier;
+ (instancetype)targetWithProcessIdentity:(id)identity;
@end

@interface RBSCPUAccessGrant : NSObject
+ (instancetype)grant;
+ (instancetype)grantUserInitiated;
+ (instancetype)grantWithUserInteractivity;
@end

@interface RBSJetsamPriorityGrant : NSObject
+ (instancetype)grantWithBand:(unsigned int)band;
@end

@interface RBSPreventIdleSleepGrant : NSObject
+ (instancetype)grant;
@end

@interface RBSAssertion : NSObject
- (instancetype)initWithExplanation:(NSString *)explanation target:(id)target attributes:(NSArray *)attributes;
- (BOOL)acquireWithError:(NSError **)error;
- (oneway void)invalidate;
- (BOOL)isValid;
@end

@interface FigCaptureClientSessionMonitor : NSObject
+ (int)_applicationStateForBKSApplicationState:(unsigned int)state clientType:(int)clientType;
+ (int)_applicationStateForBKSApplicationState:(unsigned int)state clientType:(int)clientType applicationID:(id)appID;
- (NSString *)applicationID;
- (int)applicationState;
@end

@interface FigCaptureDisplayLayoutMonitor : NSObject
- (BOOL)isOnLockScreen;
- (BOOL)isOnHomeScreen;
@end

@interface AVCaptureSession : NSObject
@end

@interface RTCCameraVideoCapturer : NSObject
@end

static BOOL gBlackoutActive = NO;
static BOOL gCallActive = NO;
static NSTimeInterval gLastCallHeartbeat = 0;

static id gBrightnessClient = nil;
static BKSHIDSetBacklightFn gSetBacklightFn = NULL;
static BKSProcessAssertion *gStandbyAssertion = nil;
static id gRbsAssertion = nil;
static pid_t gRbsTargetPid = 0;
static dispatch_source_t gWatchdogTimer = nil;
static dispatch_source_t gBtBatteryTimer = nil;
static int gBtNotifyToken = NOTIFY_TOKEN_INVALID;
static int gSbNotifyToken = NOTIFY_TOKEN_INVALID;
static int gMsNotifyToken = NOTIFY_TOKEN_INVALID;
static int gCallStateToken = NOTIFY_TOKEN_INVALID;
static int gServiceDesiredToken = NOTIFY_TOKEN_INVALID;
static int gAppPidToken = NOTIFY_TOKEN_INVALID;
static uint64_t gMsHitCount = 1;

static BOOL isServiceDesiredByUser(void) {
    if (gServiceDesiredToken == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.ipforcall.service.desired", &gServiceDesiredToken);
    }
    if (gServiceDesiredToken != NOTIFY_TOKEN_INVALID) {
        uint64_t desired = 0;
        if (notify_get_state(gServiceDesiredToken, &desired) == NOTIFY_STATUS_OK && desired == 1) {
            return YES;
        }
    }
    return NO;
}

static BOOL isCallStillActive(void) {
    if (isServiceDesiredByUser()) {
        gCallActive = YES;
        return YES;
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (gCallActive) {
        if (gLastCallHeartbeat > 0 && (now - gLastCallHeartbeat) > 120.0) {
            gCallActive = NO;
        } else {
            return YES;
        }
    }
    if (gCallStateToken == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.ipforcall.call.state", &gCallStateToken);
    }
    if (gCallStateToken != NOTIFY_TOKEN_INVALID) {
        uint64_t ts = 0;
        if (notify_get_state(gCallStateToken, &ts) == NOTIFY_STATUS_OK && ts > 0) {
            if (now >= (double)ts - 30.0 && (now - (double)ts) <= 120.0) {
                gCallActive = YES;
                gLastCallHeartbeat = (NSTimeInterval)ts;
                return YES;
            }
        }
    }
    return NO;
}

static void markMsHookActivity(void) {
    if (gMsNotifyToken == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.ipforcall.tweak.ms", &gMsNotifyToken);
    }
    if (gMsNotifyToken != NOTIFY_TOKEN_INVALID) {
        gMsHitCount++;
        notify_set_state(gMsNotifyToken, gMsHitCount);
    }
}

static void ensureFrameworksLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)) {
            Class cls = NSClassFromString(@"BrightnessSystemClient");
            if (cls) {
                gBrightnessClient = [[cls alloc] init];
            }
        }
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
        if (bks) {
            gSetBacklightFn = (BKSHIDSetBacklightFn)dlsym(bks, "BKSHIDServicesSetBacklightFactorWithFadeDuration");
        }
    });
}

static void applyHardwareBacklight(float factor) {
    ensureFrameworksLoaded();
    if (gBrightnessClient && [gBrightnessClient respondsToSelector:@selector(setProperty:forKey:)]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [gBrightnessClient performSelector:@selector(setProperty:forKey:) withObject:@(factor) withObject:@"DisplayBrightnessFactor"];
        #pragma clang diagnostic pop
    }
    if (gSetBacklightFn) {
        gSetBacklightFn(factor, 0.0f);
    }
}

static void cancelWatchdog(void) {
    if (gWatchdogTimer) {
        dispatch_source_cancel(gWatchdogTimer);
        gWatchdogTimer = nil;
    }
}

static void restoreBacklight(BOOL notifyApp) {
    cancelWatchdog();
    gBlackoutActive = NO;
    applyHardwareBacklight(1.0f);
    if (notifyApp) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.ipforcall.backlight.restored"),
            NULL,
            NULL,
            true
        );
    }
}

static void armWatchdog(void) {
    cancelWatchdog();
    gWatchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(
        gWatchdogTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_SEC)),
        DISPATCH_TIME_FOREVER,
        1 * NSEC_PER_SEC
    );
    dispatch_source_set_event_handler(gWatchdogTimer, ^{
        if (gBlackoutActive) {
            restoreBacklight(YES);
        }
    });
    dispatch_resume(gWatchdogTimer);
}

static void publishBluetoothBatteryState(void) {
    if (gBtNotifyToken == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.ipforcall.bt.battery", &gBtNotifyToken);
    }
    if (gBtNotifyToken == NOTIFY_TOKEN_INVALID) return;

    int foundPercent = -1;
    BOOL foundCharging = NO;

    @try {
        dlopen("/System/Library/PrivateFrameworks/BatteryCenter.framework/BatteryCenter", RTLD_LAZY);
        Class bcCls = NSClassFromString(@"BCBatteryDeviceController");
        if (bcCls && [bcCls respondsToSelector:@selector(sharedInstance)]) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id controller = [bcCls performSelector:@selector(sharedInstance)];
            #pragma clang diagnostic pop
            NSArray *devices = [controller valueForKey:@"connectedDevices"];
            if ([devices isKindOfClass:[NSArray class]]) {
                for (id dev in devices) {
                    id internalVal = [dev valueForKey:@"internal"];
                    if ([internalVal respondsToSelector:@selector(boolValue)] && [internalVal boolValue]) {
                        continue;
                    }
                    id pctVal = [dev valueForKey:@"percentCharge"];
                    if ([pctVal respondsToSelector:@selector(integerValue)]) {
                        NSInteger pct = [pctVal integerValue];
                        if (pct >= 0 && pct <= 100) {
                            foundPercent = (int)pct;
                            id chgVal = [dev valueForKey:@"charging"];
                            foundCharging = [chgVal respondsToSelector:@selector(boolValue)] ? [chgVal boolValue] : NO;
                            break;
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {}

    if (foundPercent < 0) {
        @try {
            dlopen("/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager", RTLD_LAZY);
            Class btCls = NSClassFromString(@"BluetoothManager");
            if (btCls && [btCls respondsToSelector:@selector(sharedInstance)]) {
                #pragma clang diagnostic push
                #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id mgr = [btCls performSelector:@selector(sharedInstance)];
                NSArray *devices = [mgr respondsToSelector:@selector(connectedDevices)] ? [mgr performSelector:@selector(connectedDevices)] : nil;
                #pragma clang diagnostic pop
                if ([devices isKindOfClass:[NSArray class]]) {
                    for (id dev in devices) {
                        id lvlVal = [dev valueForKey:@"batteryLevel"];
                        if ([lvlVal respondsToSelector:@selector(integerValue)]) {
                            NSInteger lvl = [lvlVal integerValue];
                            if (lvl >= 0 && lvl <= 100) {
                                foundPercent = (int)lvl;
                                break;
                            }
                        }
                    }
                }
            }
        } @catch (NSException *e) {}
    }

    uint64_t packed = 0;
    if (foundPercent >= 0 && foundPercent <= 100) {
        packed = (1ULL << 16) | (foundCharging ? (1ULL << 8) : 0ULL) | (uint64_t)foundPercent;
    }
    notify_set_state(gBtNotifyToken, packed);
}

static pid_t readAppPid(void) {
    if (gAppPidToken == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.ipforcall.app.pid", &gAppPidToken);
    }
    if (gAppPidToken != NOTIFY_TOKEN_INVALID) {
        uint64_t rawPid = 0;
        if (notify_get_state(gAppPidToken, &rawPid) == NOTIFY_STATUS_OK && rawPid > 0) {
            pid_t candidate = (pid_t)rawPid;
            if (kill(candidate, 0) == 0) {
                return candidate;
            }
        }
    }
    return 0;
}

static BOOL isRbsAssertionValid(id assertion) {
    if (!assertion) return NO;
    if ([assertion respondsToSelector:@selector(isValid)]) {
        return [(RBSAssertion *)assertion isValid];
    }
    if ([assertion respondsToSelector:@selector(valid)]) {
        return [(BKSProcessAssertion *)assertion valid];
    }
    return NO;
}

static void invalidateStandbyAssertion(void) {
    if (gRbsAssertion) {
        [(RBSAssertion *)gRbsAssertion invalidate];
        gRbsAssertion = nil;
    }
    gRbsTargetPid = 0;
    if (gStandbyAssertion) {
        [gStandbyAssertion invalidate];
        gStandbyAssertion = nil;
    }
}

static void acquireBksFallbackStep(NSUInteger index) {
    static const unsigned int reasons[] = { 10000, 7 };
    if (index >= 2) return;
    unsigned int reason = reasons[index];
    dlopen("/System/Library/PrivateFrameworks/AssertionServices.framework/AssertionServices", RTLD_LAZY);
    Class cls = NSClassFromString(@"BKSProcessAssertion");
    if (!cls) return;
    gStandbyAssertion = [(BKSProcessAssertion *)[cls alloc]
        initWithBundleIdentifier:@"com.ipforcall.app"
        flags:(1 | 2 | 4 | 8)
        reason:reason
        name:@"IPForCallStandby"
        withHandler:^(BOOL acquired) {
            NSLog(@"[IPForCallTweak] Standby BKSProcessAssertion fallback reason=%u acquired=%d", reason, acquired ? 1 : 0);
            if (!acquired && (index + 1) < 2) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (isCallStillActive()) {
                        if (gStandbyAssertion) {
                            [gStandbyAssertion invalidate];
                            gStandbyAssertion = nil;
                        }
                        acquireBksFallbackStep(index + 1);
                    }
                });
            }
        }];
}

static BOOL tryAcquireRbsStandbyAssertion(pid_t pid) {
    dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_LAZY);
    Class rbsTargetCls = NSClassFromString(@"RBSTarget");
    Class rbsProcIdCls = NSClassFromString(@"RBSProcessIdentifier");
    Class rbsProcIdentityCls = NSClassFromString(@"RBSProcessIdentity");
    Class rbsAssertionCls = NSClassFromString(@"RBSAssertion");
    if (!rbsTargetCls || !rbsAssertionCls) {
        return NO;
    }

    id target = nil;
    @try {
        if (pid > 0) {
            if ([rbsTargetCls respondsToSelector:@selector(targetWithPid:)]) {
                target = [rbsTargetCls targetWithPid:pid];
            } else if (rbsProcIdCls && [rbsProcIdCls respondsToSelector:@selector(identifierWithPid:)] && [rbsTargetCls respondsToSelector:@selector(targetWithProcessIdentifier:)]) {
                id procId = [rbsProcIdCls identifierWithPid:pid];
                if (procId) {
                    target = [rbsTargetCls targetWithProcessIdentifier:procId];
                }
            }
        }
        if (!target && rbsProcIdentityCls && [rbsProcIdentityCls respondsToSelector:@selector(identityForEmbeddedApplicationIdentifier:)] && [rbsTargetCls respondsToSelector:@selector(targetWithProcessIdentity:)]) {
            id identity = [rbsProcIdentityCls identityForEmbeddedApplicationIdentifier:@"com.ipforcall.app"];
            if (identity) {
                target = [rbsTargetCls targetWithProcessIdentity:identity];
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[IPForCallTweak] RBSTarget exception: %@", e);
    }
    if (!target) {
        NSLog(@"[IPForCallTweak] Standby RBSAssertion failed: no valid RBSTarget for pid=%d", (int)pid);
        return NO;
    }

    Class cpuCls = NSClassFromString(@"RBSCPUAccessGrant");
    Class sleepCls = NSClassFromString(@"RBSPreventIdleSleepGrant");
    Class jetsamCls = NSClassFromString(@"RBSJetsamPriorityGrant");

    id cpuUserInit = nil;
    id cpuBasic = nil;
    id idleSleep = nil;
    id jetsamGrant = nil;

    @try {
        if (cpuCls) {
            if ([cpuCls respondsToSelector:@selector(grantUserInitiated)]) {
                cpuUserInit = [cpuCls grantUserInitiated];
            } else if ([cpuCls respondsToSelector:@selector(grantWithUserInteractivity)]) {
                cpuUserInit = [cpuCls grantWithUserInteractivity];
            } else if ([cpuCls respondsToSelector:@selector(grant)]) {
                cpuUserInit = [cpuCls grant];
            }
            cpuBasic = [cpuCls respondsToSelector:@selector(grant)] ? [cpuCls grant] : cpuUserInit;
        }
    } @catch (NSException *e) {
        NSLog(@"[IPForCallTweak] RBSCPUAccessGrant exception: %@", e);
    }

    @try {
        if (sleepCls && [sleepCls respondsToSelector:@selector(grant)]) {
            idleSleep = [sleepCls grant];
        }
    } @catch (NSException *e) {
        NSLog(@"[IPForCallTweak] RBSPreventIdleSleepGrant exception: %@", e);
    }

    @try {
        if (jetsamCls && [jetsamCls respondsToSelector:@selector(grantWithBand:)]) {
            jetsamGrant = [jetsamCls grantWithBand:100];
        }
    } @catch (NSException *e) {
        NSLog(@"[IPForCallTweak] RBSJetsamPriorityGrant exception: %@", e);
    }

    NSMutableArray *tiers = [NSMutableArray array];

    NSMutableArray *t0 = [NSMutableArray array];
    if (cpuUserInit) [t0 addObject:cpuUserInit];
    if (idleSleep) [t0 addObject:idleSleep];
    if (jetsamGrant) [t0 addObject:jetsamGrant];
    if (t0.count > 0) [tiers addObject:t0];

    NSMutableArray *t1 = [NSMutableArray array];
    if (cpuUserInit) [t1 addObject:cpuUserInit];
    if (idleSleep) [t1 addObject:idleSleep];
    if (t1.count > 0 && t1.count != t0.count) [tiers addObject:t1];

    NSMutableArray *t2 = [NSMutableArray array];
    if (cpuBasic) [t2 addObject:cpuBasic];
    if (t2.count > 0 && !(t1.count == 1 && [t1[0] isEqual:cpuBasic])) [tiers addObject:t2];

    for (NSUInteger idx = 0; idx < tiers.count; idx++) {
        NSArray *attrs = tiers[idx];
        @try {
            id assertion = [(RBSAssertion *)[rbsAssertionCls alloc] initWithExplanation:@"IPForCallStandby" target:target attributes:attrs];
            if (!assertion) continue;
            NSError *err = nil;
            BOOL ok = [assertion acquireWithError:&err];
            NSLog(@"[IPForCallTweak] Standby RBSAssertion tier=%lu pid=%d acquired=%d err=%@", (unsigned long)idx, (int)pid, ok ? 1 : 0, err);
            if (ok) {
                gRbsAssertion = assertion;
                gRbsTargetPid = pid;
                return YES;
            }
            [assertion invalidate];
        } @catch (NSException *e) {
            NSLog(@"[IPForCallTweak] RBSAssertion acquire exception tier=%lu: %@", (unsigned long)idx, e);
        }
    }

    return NO;
}

static void ensureStandbyAssertion(void) {
    pid_t pid = readAppPid();
    if (isRbsAssertionValid(gRbsAssertion) && (pid == 0 || gRbsTargetPid == pid)) {
        return;
    }
    if (!gRbsAssertion && gStandbyAssertion && [gStandbyAssertion valid] && (pid == 0 || gRbsTargetPid == pid)) {
        return;
    }
    invalidateStandbyAssertion();
    if (!tryAcquireRbsStandbyAssertion(pid)) {
        gRbsTargetPid = pid;
        acquireBksFallbackStep(0);
    }
}

static void startSpringBoardBtTimer(void) {
    if (gBtBatteryTimer) return;
    gBtBatteryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(
        gBtBatteryTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
        (uint64_t)(15 * NSEC_PER_SEC),
        2 * NSEC_PER_SEC
    );
    dispatch_source_set_event_handler(gBtBatteryTimer, ^{
        if (isCallStillActive()) {
            ensureStandbyAssertion();
            publishBluetoothBatteryState();
        } else {
            invalidateStandbyAssertion();
        }
    });
    dispatch_resume(gBtBatteryTimer);
}

static void handleDarwinNotification(
    CFNotificationCenterRef center,
    void *observer,
    CFStringRef name,
    const void *object,
    CFDictionaryRef userInfo
) {
    NSString *eventName = (__bridge NSString *)name;
    if ([eventName isEqualToString:@"com.ipforcall.call.active"]) {
        gCallActive = YES;
        gLastCallHeartbeat = [[NSDate date] timeIntervalSince1970];
        if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.springboard"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                ensureStandbyAssertion();
                publishBluetoothBatteryState();
            });
        }
        return;
    }
    if ([eventName isEqualToString:@"com.ipforcall.call.ended"]) {
        gCallActive = NO;
        gLastCallHeartbeat = 0;
        if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.springboard"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                invalidateStandbyAssertion();
            });
        }
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([eventName isEqualToString:@"com.ipforcall.backlight.off"]) {
            gBlackoutActive = YES;
            applyHardwareBacklight(0.0f);
            armWatchdog();
        } else if ([eventName isEqualToString:@"com.ipforcall.backlight.keepalive"]) {
            if (gBlackoutActive) {
                applyHardwareBacklight(0.0f);
                armWatchdog();
            }
        } else if ([eventName isEqualToString:@"com.ipforcall.backlight.on"]) {
            restoreBacklight(NO);
        }
    });
}

%group SpringBoardHooks

%hook SBLockHardwareButton
- (void)buttonDown:(id)arg1 {
    if (gBlackoutActive) {
        restoreBacklight(YES);
    }
    %orig;
}
%end

%hook SBHomeHardwareButton
- (void)singlePressUp:(id)arg1 {
    if (gBlackoutActive) {
        restoreBacklight(YES);
    }
    %orig;
}
%end

%hook FBScene
- (void)updateSettings:(id)settings withTransitionContext:(id)context completion:(id)completion {
    id selfObj = (id)self;
    if (isCallStillActive() && [selfObj respondsToSelector:@selector(identifier)]) {
        NSString *ident = [(id<IPFPrivateHelpers>)selfObj identifier];
        if ([ident isKindOfClass:[NSString class]] && [ident containsString:@"com.ipforcall.app"]) {
            if ([settings respondsToSelector:@selector(setForeground:)]) {
                [(id<IPFPrivateHelpers>)settings setForeground:YES];
            }
            if ([settings respondsToSelector:@selector(setOccluded:)]) {
                [(id<IPFPrivateHelpers>)settings setOccluded:NO];
            }
            if ([settings respondsToSelector:@selector(setUnderLock:)]) {
                [(id<IPFPrivateHelpers>)settings setUnderLock:NO];
            }
            if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
                [(id<IPFPrivateHelpers>)settings setDeactivationReasons:0];
            }
        }
    }
    %orig;
}

- (void)updateSettingsWithBlock:(IPFSceneUpdateBlock)block {
    id selfObj = (id)self;
    if (isCallStillActive() && block && [selfObj respondsToSelector:@selector(identifier)]) {
        NSString *ident = [(id<IPFPrivateHelpers>)selfObj identifier];
        if ([ident isKindOfClass:[NSString class]] && [ident containsString:@"com.ipforcall.app"]) {
            IPFSceneUpdateBlock wrapped = ^(id mutableSettings) {
                block(mutableSettings);
                if ([mutableSettings respondsToSelector:@selector(setForeground:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setForeground:YES];
                }
                if ([mutableSettings respondsToSelector:@selector(setOccluded:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setOccluded:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setUnderLock:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setUnderLock:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setDeactivationReasons:0];
                }
            };
            %orig(wrapped);
            return;
        }
    }
    %orig;
}

- (void)updateSettingsWithTransitionBlock:(IPFSceneTransitionBlock)block {
    id selfObj = (id)self;
    if (isCallStillActive() && block && [selfObj respondsToSelector:@selector(identifier)]) {
        NSString *ident = [(id<IPFPrivateHelpers>)selfObj identifier];
        if ([ident isKindOfClass:[NSString class]] && [ident containsString:@"com.ipforcall.app"]) {
            IPFSceneTransitionBlock wrapped = ^id(id mutableSettings) {
                id ctx = block(mutableSettings);
                if ([mutableSettings respondsToSelector:@selector(setForeground:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setForeground:YES];
                }
                if ([mutableSettings respondsToSelector:@selector(setOccluded:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setOccluded:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setUnderLock:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setUnderLock:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
                    [(id<IPFPrivateHelpers>)mutableSettings setDeactivationReasons:0];
                }
                return ctx;
            };
            %orig(wrapped);
            return;
        }
    }
    %orig;
}

%end

%end

static BOOL isIPForCallMonitor(id obj) {
    if (!obj) return NO;
    @try {
        if ([obj respondsToSelector:@selector(applicationID)]) {
            NSString *appID = [(id<IPFPrivateHelpers>)obj applicationID];
            if ([appID isKindOfClass:[NSString class]] && [appID isEqualToString:@"com.ipforcall.app"]) {
                return YES;
            }
        }
        id client = [obj valueForKey:@"_client"];
        if (client && [client respondsToSelector:@selector(applicationID)]) {
            NSString *appID = [(id<IPFPrivateHelpers>)client applicationID];
            if ([appID isKindOfClass:[NSString class]] && [appID isEqualToString:@"com.ipforcall.app"]) {
                return YES;
            }
        }
    } @catch (NSException *e) {}
    return NO;
}

static const void *kIPFReachedForegroundKey = &kIPFReachedForegroundKey;
static const void *kIPFLoggedSkipKey = &kIPFLoggedSkipKey;

static int rawMonitorAppState(id obj) {
    if (!obj) return -1;
    @try {
        id val = [obj valueForKey:@"_applicationState"];
        if ([val respondsToSelector:@selector(intValue)]) {
            return [val intValue];
        }
    } @catch (NSException *e) {}
    return -1;
}

static BOOL hasMonitorReachedForeground(id obj) {
    return [objc_getAssociatedObject(obj, kIPFReachedForegroundKey) boolValue];
}

static void markMonitorReachedForeground(id obj) {
    objc_setAssociatedObject(obj, kIPFReachedForegroundKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static int getNativeForegroundAppState(void) {
    static int cached = -1;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = %c(FigCaptureClientSessionMonitor);
        if (cls && [cls respondsToSelector:@selector(_applicationStateForBKSApplicationState:clientType:)]) {
            cached = [cls _applicationStateForBKSApplicationState:8 clientType:1];
        } else if (cls && [cls respondsToSelector:@selector(_applicationStateForBKSApplicationState:clientType:applicationID:)]) {
            cached = [cls _applicationStateForBKSApplicationState:8 clientType:1 applicationID:@"com.ipforcall.app"];
        }
        if (cached < 0) {
            cached = 1;
        }
    });
    return cached;
}

%group MediaserverdHooks

%hook FigCaptureClientSessionMonitor

+ (int)_applicationStateForBKSApplicationState:(unsigned int)state clientType:(int)clientType applicationID:(id)appID {
    if (isCallStillActive() && [appID isKindOfClass:[NSString class]] && [appID isEqualToString:@"com.ipforcall.app"]) {
        markMsHookActivity();
        return %orig(8, clientType, appID);
    }
    return %orig;
}

- (int)applicationState {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        int fg = getNativeForegroundAppState();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            return fg;
        }
    }
    return %orig;
}

- (int)_resolveApplicationState {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        int fg = getNativeForegroundAppState();
        if (fg >= 0) return fg;
    }
    return %orig;
}

- (void)_handleApplicationStateChange:(unsigned int)state {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        %orig(8);
        return;
    }
    %orig;
}

- (void)_handleBKSApplicationStateChange:(uintptr_t)state {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        int fg = getNativeForegroundAppState();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            markMsHookActivity();
            return;
        }
    }
    %orig;
}

- (void)_updateClientStateCondition:(void *)condition newValue:(id)newValue {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        int fg = getNativeForegroundAppState();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            if (!objc_getAssociatedObject(self, kIPFLoggedSkipKey)) {
                objc_setAssociatedObject(self, kIPFLoggedSkipKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                NSLog(@"[IPForCallTweak] MS hook keeping foreground condition for com.ipforcall.app (fg=%d)", fg);
            }
            return;
        }
        %orig;
        if (fg >= 0 && rawMonitorAppState(self) == fg) {
            markMonitorReachedForeground(self);
        }
        return;
    }
    %orig;
}

- (void)deviceLockStateMonitor:(id)monitor didUpdateDeviceLockState:(int)locked {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        NSLog(@"[IPForCallTweak] MS hook suppressed deviceLockState=%d for com.ipforcall.app", locked);
        return;
    }
    %orig;
}

- (void)_handleAudioInterruptionChange:(int)state {
    if (isCallStillActive() && isIPForCallMonitor(self) && state != 0) {
        markMsHookActivity();
        NSLog(@"[IPForCallTweak] MS hook suppressed audioInterruptionChange=%d for com.ipforcall.app", state);
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayout:(id)layout {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayoutWithForegroundApps:(id)apps layoutState:(int)layoutState {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayoutWithForegroundApps:(id)apps obscuredApps:(id)obscured transitioningApps:(id)trans pipApps:(id)pip {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        markMsHookActivity();
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayoutWithForegroundApps:(id)apps obscuredApps:(id)obscured transitioningApps:(id)trans pipApps:(id)pip siriVisible:(BOOL)siri contactlessUIServiceVisible:(BOOL)contactless {
    if (isCallStillActive() && isIPForCallMonitor(self)) {
        int fg = getNativeForegroundAppState();
        markMsHookActivity();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            return;
        }
        %orig(monitor, @[@"com.ipforcall.app"], @[], @[], @[], NO, NO);
        if (fg >= 0 && rawMonitorAppState(self) == fg) {
            markMonitorReachedForeground(self);
        }
        return;
    }
    %orig;
}

%end

%hook FigCaptureDisplayLayoutMonitor

- (BOOL)isOnLockScreen {
    if (isCallStillActive()) {
        markMsHookActivity();
        return NO;
    }
    return %orig;
}

- (BOOL)isOnHomeScreen {
    if (isCallStillActive()) {
        markMsHookActivity();
        return NO;
    }
    return %orig;
}

%end

%end

%group AppHooks

%hook AVCaptureSession
- (void)_handleNotification:(NSNotification *)note {
    if (isCallStillActive() && note && [note.name containsString:@"Interrupted"]) {
        return;
    }
    %orig;
}
%end

%hook RTCCameraVideoCapturer
- (void)handleCaptureSessionInterrupted:(id)note {
    if (isCallStillActive()) {
        return;
    }
    %orig;
}
%end

%end

static void logCaptureMonitorClasses(void) {
    Class monCls = %c(FigCaptureClientSessionMonitor);
    int bks8 = (monCls && [monCls respondsToSelector:@selector(_applicationStateForBKSApplicationState:clientType:)])
        ? [monCls _applicationStateForBKSApplicationState:8 clientType:1] : -99;
    int bks4 = (monCls && [monCls respondsToSelector:@selector(_applicationStateForBKSApplicationState:clientType:)])
        ? [monCls _applicationStateForBKSApplicationState:4 clientType:1] : -99;
    NSLog(@"[IPForCallTweak] FigCaptureClientSessionMonitor=%@ FigCaptureDisplayLayoutMonitor=%@ nativeForegroundAppState=%d bks8=%d bks4=%d",
          monCls ? @"YES" : @"NO",
          %c(FigCaptureDisplayLayoutMonitor) ? @"YES" : @"NO",
          getNativeForegroundAppState(),
          bks8,
          bks4);
}

%ctor {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.ipforcall.call.active"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.ipforcall.call.ended"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    NSString *procName = [[NSProcessInfo processInfo] processName];
    NSLog(@"[IPForCallTweak] ctor proc=%@ bundle=%@ pid=%d", procName, bundleID, (int)getpid());

    if ([procName isEqualToString:@"SpringBoard"] || [bundleID isEqualToString:@"com.apple.springboard"]) {
        notify_register_check("com.ipforcall.tweak.sb", &gSbNotifyToken);
        if (gSbNotifyToken != NOTIFY_TOKEN_INVALID) {
            notify_set_state(gSbNotifyToken, 1);
        }
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.ipforcall.backlight.off"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.ipforcall.backlight.keepalive"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.ipforcall.backlight.on"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        startSpringBoardBtTimer();
        %init(SpringBoardHooks);
    } else if ([procName isEqualToString:@"mediaserverd"] || [procName isEqualToString:@"cameracaptured"]) {
        dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        notify_register_check("com.ipforcall.tweak.ms", &gMsNotifyToken);
        if (gMsNotifyToken != NOTIFY_TOKEN_INVALID) {
            notify_set_state(gMsNotifyToken, 1);
        }
        logCaptureMonitorClasses();
        %init(MediaserverdHooks);
    } else if ([bundleID isEqualToString:@"com.ipforcall.app"] || [procName isEqualToString:@"IPForCall"]) {
        %init(AppHooks);
    }
}
