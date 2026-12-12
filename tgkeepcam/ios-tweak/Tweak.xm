#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <errno.h>
#import <notify.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <signal.h>
#import <time.h>
#import <unistd.h>

static NSString *const kTGKPrefsPath = @"/var/mobile/Library/Preferences/com.tgkeepcam.prefs.plist";
static NSString *const kTelegramBundleID = @"ph.telegra.Telegraph";

typedef void (*TGKBacklightFn)(float factor, float duration);
typedef void (^TGKSceneUpdateBlock)(id);
typedef id (^TGKSceneTransitionBlock)(id);

@protocol TGKPrivateHelpers
@optional
- (NSString *)identifier;
- (NSString *)applicationID;
- (void)setForeground:(BOOL)foreground;
- (void)setOccluded:(BOOL)occluded;
- (void)setUnderLock:(BOOL)underLock;
- (void)setDeactivationReasons:(NSUInteger)reasons;
- (void)sceneWillEnterForeground:(UIScene *)scene;
- (void)sceneDidBecomeActive:(UIScene *)scene;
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

@interface FBSOpenApplicationOptions : NSObject
+ (instancetype)optionsWithDictionary:(NSDictionary *)dictionary;
@end

@interface FBSOpenApplicationService : NSObject
+ (instancetype)serviceWithDefaultShellEndpoint;
- (void)openApplication:(NSString *)bundleID withOptions:(id)options completion:(void (^)(id process, NSError *error))completion;
@end

@interface RBSLaunchContext : NSObject
+ (instancetype)contextWithIdentity:(id)identity;
@end

@interface RBSLaunchRequest : NSObject
- (instancetype)initWithContext:(id)context;
- (BOOL)execute:(NSError **)error;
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

@interface AVCaptureSession (TGKPrivate)
- (void)_handleNotification:(NSNotification *)note;
@end

@interface RTCCameraVideoCapturer : NSObject
- (void)handleCaptureSessionInterrupted:(id)note;
@end

@interface CXProvider : NSObject
- (void)reportNewIncomingCallWithUUID:(NSUUID *)UUID update:(id)update completion:(void (^)(NSError *error))completion;
- (void)reportCallWithUUID:(NSUUID *)UUID endedAtDate:(NSDate *)dateEnded reason:(NSInteger)endedReason;
@end

@interface CXEndCallAction : NSObject
- (NSUUID *)callUUID;
- (void)fulfill;
- (void)fulfillWithDateEnded:(NSDate *)dateEnded;
- (void)fail;
@end

@interface CXAnswerCallAction : NSObject
- (NSUUID *)callUUID;
- (void)fail;
@end

@interface UIScene (TGKPrivate)
- (instancetype)initWithSession:(UISceneSession *)session connectionOptions:(UISceneConnectionOptions *)connectionOptions;
@end

@interface MTProto : NSObject
- (void)pause;
- (void)resume;
- (BOOL)isPaused;
- (void)setShouldStayConnected:(BOOL)shouldStayConnected;
@end

@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (void)lockUIFromSource:(int)source withOptions:(id)options;
@end

@interface SBBacklightController : NSObject
+ (instancetype)sharedInstanceIfExists;
+ (instancetype)sharedInstance;
- (BOOL)screenIsOn;
- (void)turnOnScreenFullyWithBacklightSource:(long long)source;
- (void)setBacklightFactor:(float)factor source:(long long)source;
@end

@interface SpringBoard : UIApplication
- (void)_simulateLockButtonPress;
@end

@interface SBLockHardwareButton : NSObject
- (void)buttonDown:(id)arg1;
- (void)singlePress:(id)arg1;
- (void)singlePressUp:(id)arg1;
@end

@interface SBLockHardwareButtonActions : NSObject
- (void)performInitialButtonDownActions;
- (void)performSinglePressAction;
- (void)performFinalButtonUpActions;
@end

static os_unfair_lock gNotifyLock = OS_UNFAIR_LOCK_INIT;
static int gTokEnabled = NOTIFY_TOKEN_INVALID;
static int gTokAutoWake = NOTIFY_TOKEN_INVALID;
static int gTokAutoScreenOff = NOTIFY_TOKEN_INVALID;
static int gTokSbPid = NOTIFY_TOKEN_INVALID;
static int gTokMsPid = NOTIFY_TOKEN_INVALID;
static int gTokTgPid = NOTIFY_TOKEN_INVALID;
static int gTokSbPing = NOTIFY_TOKEN_INVALID;
static int gTokMsPing = NOTIFY_TOKEN_INVALID;
static int gTokTgPing = NOTIFY_TOKEN_INVALID;
static int gTokMsHits = NOTIFY_TOKEN_INVALID;
static int gTokTgVideoActive = NOTIFY_TOKEN_INVALID;
static int gTokTgHeartbeat = NOTIFY_TOKEN_INVALID;
static int gTokTgBlocked = NOTIFY_TOKEN_INVALID;
static int gTokTgKeeperActive = NOTIFY_TOKEN_INVALID;
static int gTokSbAssertionActive = NOTIFY_TOKEN_INVALID;
static int gTokSbWakeCount = NOTIFY_TOKEN_INVALID;
static int gTokSbBlackoutActive = NOTIFY_TOKEN_INVALID;

static BOOL gIsSpringBoard = NO;
static BOOL gIsMediaserverd = NO;
static BOOL gIsTelegram = NO;

static uint64_t gSbPingCount = 0;
static uint64_t gMsPingCount = 0;
static uint64_t gTgPingCount = 0;
static uint64_t gMsHitCount = 0;
static uint64_t gBlockedCount = 0;
static uint64_t gSbWakeCount = 0;
static NSTimeInterval gLastWakeAttemptTime = 0;
static BOOL gWakeInFlight = NO;

static BKSProcessAssertion *gStandbyAssertion = nil;
static id gRbsAssertion = nil;
static pid_t gRbsTargetPid = 0;
static dispatch_source_t gSbWatchdogTimer = nil;

static id gTgkBrightnessClient = nil;
static TGKBacklightFn gTgkSetBacklightFn = NULL;
static BOOL gTgkBlackoutActive = NO;
static BOOL gUserManuallyWokeForCurrentCall = NO;
static BOOL gNeedsBrightnessRestoreOnWake = NO;
static BOOL gSimulatingPostCallLock = NO;
static BOOL gSbVideoCallActive = NO;
static BOOL gSbCallIncoming = NO;
static NSTimeInterval gSbCallIncomingTime = 0;
static BOOL gConsumedLockPressInCall = NO;
static NSTimeInterval gLastPowerToggleTime = 0;
static UIWindow *gTouchGuardWindow = nil;
static uint64_t gCallGen = 0;
static dispatch_source_t gTgkBlackoutKeepaliveTimer = nil;

static NSHashTable<AVCaptureSession *> *gActiveCaptureSessions = nil;
static id gCaptureLock = nil;
static dispatch_source_t gTgHeartbeatTimer = nil;
static dispatch_source_t gTgIdleNudgeTimer = nil;
static NSMutableSet<NSString *> *gActiveCallUUIDs = nil;
static NSTimeInterval gCallKitStateUpdatedAt = 0;
static BOOL gPostingSyntheticActive = NO;
static BOOL gStartingSilentKeeper = NO;
static BOOL gSceneActivatedOnce = NO;
static BOOL gSceneEnteredBackgroundUnblocked = NO;
static uint64_t gIdleWatchdogTick = 0;
static id gKeeperLock = nil;
static AVAudioPlayer *gSilentKeeperPlayer = nil;

static id gSwizzleLock = nil;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigMethodImps = nil;

static uint64_t tgkReadState(const char *name, int *tokenPtr) {
    uint64_t val = 0;
    os_unfair_lock_lock(&gNotifyLock);
    if (*tokenPtr == NOTIFY_TOKEN_INVALID) {
        notify_register_check(name, tokenPtr);
    }
    if (*tokenPtr != NOTIFY_TOKEN_INVALID) {
        if (notify_get_state(*tokenPtr, &val) != NOTIFY_STATUS_OK) {
            val = 0;
        }
    }
    os_unfair_lock_unlock(&gNotifyLock);
    return val;
}

static void tgkWriteState(const char *name, int *tokenPtr, uint64_t val) {
    os_unfair_lock_lock(&gNotifyLock);
    if (*tokenPtr == NOTIFY_TOKEN_INVALID) {
        notify_register_check(name, tokenPtr);
    }
    if (*tokenPtr != NOTIFY_TOKEN_INVALID) {
        notify_set_state(*tokenPtr, val);
    }
    os_unfair_lock_unlock(&gNotifyLock);
}

static BOOL isTgKeepEnabled(void) {
    uint64_t val = tgkReadState("com.tgkeepcam.enabled", &gTokEnabled);
    // 0 = unset (default ON), 1 = enabled, 2 = explicitly disabled
    return val != 2;
}

static BOOL isAutoWakeEnabled(void) {
    uint64_t val = tgkReadState("com.tgkeepcam.autowake", &gTokAutoWake);
    return val != 2;
}

static BOOL isAutoScreenOffEnabled(void) {
    uint64_t val = tgkReadState("com.tgkeepcam.autoscreenoff", &gTokAutoScreenOff);
    return val != 2;
}

static BOOL hasActiveCaptureSession(void) {
    if (!gCaptureLock || !gActiveCaptureSessions) return NO;
    @synchronized (gCaptureLock) {
        return gActiveCaptureSessions.allObjects.count > 0;
    }
}

static BOOL hasActiveCallKitCall(void) {
    if (!gCaptureLock || !gActiveCallUUIDs) return NO;
    @synchronized (gCaptureLock) {
        if (gActiveCallUUIDs.count == 0) {
            return NO;
        }
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!hasActiveCaptureSession() && gCallKitStateUpdatedAt > 0 && (now - gCallKitStateUpdatedAt) > 90.0) {
            [gActiveCallUUIDs removeAllObjects];
            gCallKitStateUpdatedAt = now;
            NSLog(@"[TGKeepCamTweak] Auto-cleared stale CallKit UUIDs");
            return NO;
        }
        return YES;
    }
}

static void markCallKitUUIDActive(NSUUID *uuid) {
    if (!gCaptureLock || !gActiveCallUUIDs) return;
    @synchronized (gCaptureLock) {
        NSString *key = uuid.UUIDString ?: @"default-call";
        [gActiveCallUUIDs addObject:key];
        gCallKitStateUpdatedAt = [[NSDate date] timeIntervalSince1970];
    }
}

static void markCallKitUUIDEnded(NSUUID *uuid) {
    if (!gCaptureLock || !gActiveCallUUIDs) return;
    @synchronized (gCaptureLock) {
        if (uuid.UUIDString) {
            [gActiveCallUUIDs removeObject:uuid.UUIDString];
        } else {
            [gActiveCallUUIDs removeAllObjects];
        }
        gCallKitStateUpdatedAt = [[NSDate date] timeIntervalSince1970];
    }
}

static pid_t readTelegramPidIfAlive(void) {
    uint64_t raw = tgkReadState("com.tgkeepcam.tweak.tg", &gTokTgPid);
    if (raw == 0) return 0;
    pid_t pid = (pid_t)raw;
    if (pid <= 1) return 0;
    if (kill(pid, 0) == 0 || errno == EPERM) {
        return pid;
    }
    if (errno == ESRCH) {
        // Telegram exited or was force-closed; clean up stale state.
        tgkWriteState("com.tgkeepcam.tweak.tg", &gTokTgPid, 0);
        tgkWriteState("com.tgkeepcam.tg.video_active", &gTokTgVideoActive, 0);
        tgkWriteState("com.tgkeepcam.tg.heartbeat", &gTokTgHeartbeat, 0);
    }
    return 0;
}

static BOOL isTgVideoActive(void) {
    if (gIsTelegram) {
        return hasActiveCaptureSession();
    }
    uint64_t active = tgkReadState("com.tgkeepcam.tg.video_active", &gTokTgVideoActive);
    if (active != 1) {
        return NO;
    }
    if (gIsSpringBoard && readTelegramPidIfAlive() == 0) {
        return NO;
    }
    uint64_t hb = tgkReadState("com.tgkeepcam.tg.heartbeat", &gTokTgHeartbeat);
    if (hb > 0) {
        uint64_t now = (uint64_t)time(NULL);
        if (now > hb && (now - hb) > 60) {
            return NO;
        }
    }
    return YES;
}

static void recordBlockedEvent(NSString *label) {
    os_unfair_lock_lock(&gNotifyLock);
    gBlockedCount++;
    uint64_t count = gBlockedCount;
    if (gTokTgBlocked == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.tgkeepcam.tg.blocked_events", &gTokTgBlocked);
    }
    if (gTokTgBlocked != NOTIFY_TOKEN_INVALID) {
        notify_set_state(gTokTgBlocked, count);
    }
    os_unfair_lock_unlock(&gNotifyLock);
    NSLog(@"[TGKeepCamTweak] suppressed=%@ total=%llu", label ?: @"(nil)", (unsigned long long)count);
}

static void recordMsHit(void) {
    os_unfair_lock_lock(&gNotifyLock);
    gMsHitCount++;
    uint64_t count = gMsHitCount;
    if (gTokMsHits == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.tgkeepcam.ms.hits", &gTokMsHits);
    }
    if (gTokMsHits != NOTIFY_TOKEN_INVALID) {
        notify_set_state(gTokMsHits, count);
    }
    os_unfair_lock_unlock(&gNotifyLock);
}

#pragma mark - SpringBoard Standby Assertions, Auto-Wake, Blackout & Scene Hooks

static void loadPersistedPrefs(BOOL *outEnabled, BOOL *outAutoWake, BOOL *outAutoScreenOff) {
    BOOL en = YES;
    BOOL wake = YES;
    BOOL scr = YES;
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kTGKPrefsPath];
    if ([dict isKindOfClass:[NSDictionary class]]) {
        id vEn = dict[@"enabled"];
        if ([vEn respondsToSelector:@selector(boolValue)]) en = [vEn boolValue];
        id vWake = dict[@"autoWake"];
        if ([vWake respondsToSelector:@selector(boolValue)]) wake = [vWake boolValue];
        id vScr = dict[@"autoScreenOff"];
        if ([vScr respondsToSelector:@selector(boolValue)]) scr = [vScr boolValue];
    }
    if (outEnabled) *outEnabled = en;
    if (outAutoWake) *outAutoWake = wake;
    if (outAutoScreenOff) *outAutoScreenOff = scr;
}

static void savePersistedPrefs(BOOL enabled, BOOL autoWake, BOOL autoScreenOff) {
    NSDictionary *dict = @{
        @"enabled": @(enabled),
        @"autoWake": @(autoWake),
        @"autoScreenOff": @(autoScreenOff)
    };
    [dict writeToFile:kTGKPrefsPath atomically:YES];
}

static BOOL shouldHoldTelegramAssertion(void) {
    return isTgKeepEnabled() && (isAutoWakeEnabled() || isTgVideoActive());
}

static BOOL shouldKeepTelegramAwake(void) {
    if (gIsTelegram) {
        return isTgKeepEnabled() && (isAutoWakeEnabled() || hasActiveCaptureSession());
    }
    return isTgKeepEnabled() && (isAutoWakeEnabled() || isTgVideoActive());
}

static void ensureTgkBacklightFrameworks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)) {
            Class cls = NSClassFromString(@"BrightnessSystemClient");
            if (cls) {
                gTgkBrightnessClient = [[cls alloc] init];
            }
        }
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
        if (bks) {
            gTgkSetBacklightFn = (TGKBacklightFn)dlsym(bks, "BKSHIDServicesSetBacklightFactorWithFadeDuration");
        }
    });
}

static void applyTgkBacklightWithDuration(float factor, float duration) {
    ensureTgkBacklightFrameworks();
    if (gTgkBrightnessClient && [gTgkBrightnessClient respondsToSelector:@selector(setProperty:forKey:)]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [gTgkBrightnessClient performSelector:@selector(setProperty:forKey:) withObject:@(factor) withObject:@"DisplayBrightnessFactor"];
        #pragma clang diagnostic pop
    }
    if (gTgkSetBacklightFn) {
        gTgkSetBacklightFn(factor, duration);
    }
}

static void restoreCoreBrightnessOnly(void) {
    ensureTgkBacklightFrameworks();
    if (gTgkBrightnessClient && [gTgkBrightnessClient respondsToSelector:@selector(setProperty:forKey:)]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [gTgkBrightnessClient performSelector:@selector(setProperty:forKey:) withObject:@(1.0f) withObject:@"DisplayBrightnessFactor"];
        #pragma clang diagnostic pop
    }
}

static BOOL isAnyTgCallActiveInSpringBoard(void) {
    if (gSbVideoCallActive || isTgVideoActive()) {
        return YES;
    }
    if (gSbCallIncoming) {
        NSTimeInterval elapsed = [[NSDate date] timeIntervalSince1970] - gSbCallIncomingTime;
        if (elapsed >= 0 && elapsed < 35.0) {
            return YES;
        }
        gSbCallIncoming = NO;
    }
    return NO;
}

static void showTgkTouchGuardWindow(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            showTgkTouchGuardWindow();
        });
        return;
    }
    if (!gTouchGuardWindow) {
        UIWindow *win = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] &&
                    (scene.activationState == UISceneActivationStateForegroundActive ||
                     scene.activationState == UISceneActivationStateForegroundInactive)) {
                    win = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
                    break;
                }
            }
            if (!win) {
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if ([scene isKindOfClass:[UIWindowScene class]]) {
                        win = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
                        break;
                    }
                }
            }
        }
        if (!win) {
            win = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        }
        win.windowLevel = UIWindowLevelAlert + 5000.0;
        win.backgroundColor = [UIColor blackColor];
        win.alpha = 1.0;
        win.userInteractionEnabled = YES;
        win.rootViewController = [[UIViewController alloc] init];
        gTouchGuardWindow = win;
    }
    gTouchGuardWindow.frame = [UIScreen mainScreen].bounds;
    gTouchGuardWindow.hidden = NO;
}

static void hideTgkTouchGuardWindow(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            hideTgkTouchGuardWindow();
        });
        return;
    }
    if (gTouchGuardWindow) {
        gTouchGuardWindow.hidden = YES;
    }
}

static void ensureScreenOnForManualWake(void) {
    Class blCls = NSClassFromString(@"SBBacklightController");
    id bl = nil;
    if (blCls) {
        if ([blCls respondsToSelector:@selector(sharedInstanceIfExists)]) {
            bl = [(id)blCls sharedInstanceIfExists];
        }
        if (!bl && [blCls respondsToSelector:@selector(sharedInstance)]) {
            bl = [(id)blCls sharedInstance];
        }
    }
    if (bl && [bl respondsToSelector:@selector(screenIsOn)] && ![(SBBacklightController *)bl screenIsOn]) {
        if ([bl respondsToSelector:@selector(turnOnScreenFullyWithBacklightSource:)]) {
            [(SBBacklightController *)bl turnOnScreenFullyWithBacklightSource:1];
        }
    }
}

static void stopTgkBlackoutKeepaliveTimer(void) {
    if (gTgkBlackoutKeepaliveTimer) {
        dispatch_source_cancel(gTgkBlackoutKeepaliveTimer);
        gTgkBlackoutKeepaliveTimer = nil;
    }
}

static void restoreTgkBacklight(BOOL userInitiated) {
    stopTgkBlackoutKeepaliveTimer();
    hideTgkTouchGuardWindow();
    if (userInitiated) {
        gUserManuallyWokeForCurrentCall = YES;
    }
    if (gTgkBlackoutActive) {
        gTgkBlackoutActive = NO;
        gNeedsBrightnessRestoreOnWake = NO;
        tgkWriteState("com.tgkeepcam.sb.blackout_active", &gTokSbBlackoutActive, 0);
        applyTgkBacklightWithDuration(1.0f, 0.0f);
        NSLog(@"[TGKeepCamTweak] Auto-blackout RESTORED (user=%d)", userInitiated ? 1 : 0);
    }
}

static void lockDeviceAndKeepScreenOffAfterCall(uint64_t expectedGen) {
    if (expectedGen != gCallGen || isAnyTgCallActiveInSpringBoard() || gUserManuallyWokeForCurrentCall) {
        return;
    }
    Class blCls = NSClassFromString(@"SBBacklightController");
    id bl = nil;
    if (blCls) {
        if ([blCls respondsToSelector:@selector(sharedInstanceIfExists)]) {
            bl = [(id)blCls sharedInstanceIfExists];
        }
        if (!bl && [blCls respondsToSelector:@selector(sharedInstance)]) {
            bl = [(id)blCls sharedInstance];
        }
    }
    BOOL isOn = (bl && [bl respondsToSelector:@selector(screenIsOn)]) ? [(SBBacklightController *)bl screenIsOn] : YES;
    if (!isOn) {
        NSLog(@"[TGKeepCamTweak] Post-call screen already OFF");
        return;
    }
    Class lockCls = NSClassFromString(@"SBLockScreenManager");
    id lockMgr = (lockCls && [lockCls respondsToSelector:@selector(sharedInstance)]) ? [(id)lockCls sharedInstance] : nil;
    if (lockMgr && [lockMgr respondsToSelector:@selector(lockUIFromSource:withOptions:)]) {
        [(SBLockScreenManager *)lockMgr lockUIFromSource:1 withOptions:nil];
        NSLog(@"[TGKeepCamTweak] Post-call lockUIFromSource invoked");
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (expectedGen != gCallGen || isAnyTgCallActiveInSpringBoard() || gUserManuallyWokeForCurrentCall) {
            return;
        }
        BOOL stillOn = (bl && [bl respondsToSelector:@selector(screenIsOn)]) ? [(SBBacklightController *)bl screenIsOn] : YES;
        if (stillOn) {
            UIApplication *app = [UIApplication sharedApplication];
            if ([app respondsToSelector:@selector(_simulateLockButtonPress)]) {
                gSimulatingPostCallLock = YES;
                [(SpringBoard *)app _simulateLockButtonPress];
                NSLog(@"[TGKeepCamTweak] Post-call _simulateLockButtonPress invoked to sleep display");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    gSimulatingPostCallLock = NO;
                });
            }
        }
    });
}

static void handlePostCallBlackoutCleanup(void) {
    hideTgkTouchGuardWindow();
    if (gTgkBlackoutActive && isTgKeepEnabled() && isAutoScreenOffEnabled() && !gUserManuallyWokeForCurrentCall) {
        stopTgkBlackoutKeepaliveTimer();
        gTgkBlackoutActive = NO;
        tgkWriteState("com.tgkeepcam.sb.blackout_active", &gTokSbBlackoutActive, 0);
        gNeedsBrightnessRestoreOnWake = YES;
        uint64_t expectedGen = gCallGen;
        NSLog(@"[TGKeepCamTweak] Post-call keeping screen OFF & locking");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            lockDeviceAndKeepScreenOffAfterCall(expectedGen);
        });
    } else {
        gNeedsBrightnessRestoreOnWake = NO;
        restoreTgkBacklight(NO);
    }
}

static void startTgkBlackoutKeepaliveTimer(void) {
    stopTgkBlackoutKeepaliveTimer();
    gTgkBlackoutKeepaliveTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(
        gTgkBlackoutKeepaliveTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
        (uint64_t)(10 * NSEC_PER_SEC),
        1 * NSEC_PER_SEC
    );
    dispatch_source_set_event_handler(gTgkBlackoutKeepaliveTimer, ^{
        if (gTgkBlackoutActive && isTgKeepEnabled() && isAutoScreenOffEnabled() && isAnyTgCallActiveInSpringBoard() && !gUserManuallyWokeForCurrentCall) {
            showTgkTouchGuardWindow();
            applyTgkBacklightWithDuration(0.0f, 0.0f);
        } else if (!isAnyTgCallActiveInSpringBoard()) {
            gSbCallIncoming = NO;
            handlePostCallBlackoutCleanup();
        } else {
            restoreTgkBacklight(NO);
        }
    });
    dispatch_resume(gTgkBlackoutKeepaliveTimer);
}

static void engageTgkBlackoutNow(NSString *reason) {
    if (!isTgKeepEnabled() || !isAutoScreenOffEnabled()) {
        return;
    }
    gUserManuallyWokeForCurrentCall = NO;
    gNeedsBrightnessRestoreOnWake = NO;
    gTgkBlackoutActive = YES;
    tgkWriteState("com.tgkeepcam.sb.blackout_active", &gTokSbBlackoutActive, 1);
    showTgkTouchGuardWindow();
    applyTgkBacklightWithDuration(0.0f, 0.0f);
    startTgkBlackoutKeepaliveTimer();
    NSLog(@"[TGKeepCamTweak] Auto-blackout ENGAGED immediately (%@)", reason ?: @"call");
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
    tgkWriteState("com.tgkeepcam.sb.assertion_active", &gTokSbAssertionActive, 0);
}

static void acquireBksFallbackStep(NSUInteger index) {
    static const unsigned int reasons[] = { 10000, 7 };
    if (index >= 2) return;
    unsigned int reason = reasons[index];
    dlopen("/System/Library/PrivateFrameworks/AssertionServices.framework/AssertionServices", RTLD_LAZY);
    Class cls = NSClassFromString(@"BKSProcessAssertion");
    if (!cls) return;
    gStandbyAssertion = [(BKSProcessAssertion *)[cls alloc]
        initWithBundleIdentifier:kTelegramBundleID
        flags:(1 | 2 | 4 | 8)
        reason:reason
        name:@"TGKeepCamStandby"
        withHandler:^(BOOL acquired) {
            NSLog(@"[TGKeepCamTweak] Standby BKSProcessAssertion reason=%u acquired=%d", reason, acquired ? 1 : 0);
            if (acquired) {
                tgkWriteState("com.tgkeepcam.sb.assertion_active", &gTokSbAssertionActive, 1);
            } else if ((index + 1) < 2) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (shouldHoldTelegramAssertion()) {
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
            id identity = [rbsProcIdentityCls identityForEmbeddedApplicationIdentifier:kTelegramBundleID];
            if (identity) {
                target = [rbsTargetCls targetWithProcessIdentity:identity];
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[TGKeepCamTweak] RBSTarget exception: %@", e);
    }
    if (!target) {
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
        if (sleepCls && [sleepCls respondsToSelector:@selector(grant)]) {
            idleSleep = [sleepCls grant];
        }
        if (jetsamCls && [jetsamCls respondsToSelector:@selector(grantWithBand:)]) {
            jetsamGrant = [jetsamCls grantWithBand:100];
        }
    } @catch (NSException *e) {}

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
    if (t2.count > 0) [tiers addObject:t2];

    for (NSUInteger idx = 0; idx < tiers.count; idx++) {
        NSArray *attrs = tiers[idx];
        @try {
            id assertion = [(RBSAssertion *)[rbsAssertionCls alloc] initWithExplanation:@"TGKeepCamStandby" target:target attributes:attrs];
            if (!assertion) continue;
            NSError *err = nil;
            BOOL ok = [assertion acquireWithError:&err];
            NSLog(@"[TGKeepCamTweak] Standby RBSAssertion tier=%lu pid=%d acquired=%d err=%@", (unsigned long)idx, (int)pid, ok ? 1 : 0, err);
            if (ok) {
                gRbsAssertion = assertion;
                gRbsTargetPid = pid;
                return YES;
            }
            [assertion invalidate];
        } @catch (NSException *e) {}
    }
    return NO;
}

static void ensureStandbyAssertion(void) {
    pid_t pid = readTelegramPidIfAlive();
    if (isRbsAssertionValid(gRbsAssertion) && (pid == 0 || gRbsTargetPid == pid)) {
        tgkWriteState("com.tgkeepcam.sb.assertion_active", &gTokSbAssertionActive, 1);
        return;
    }
    if (!gRbsAssertion && gStandbyAssertion && [gStandbyAssertion valid] && (pid == 0 || gRbsTargetPid == pid)) {
        tgkWriteState("com.tgkeepcam.sb.assertion_active", &gTokSbAssertionActive, 1);
        return;
    }
    invalidateStandbyAssertion();
    if (tryAcquireRbsStandbyAssertion(pid)) {
        tgkWriteState("com.tgkeepcam.sb.assertion_active", &gTokSbAssertionActive, 1);
    } else {
        gRbsTargetPid = pid;
        acquireBksFallbackStep(0);
    }
}

static BOOL tryRbsLaunchTelegramBackground(void) {
    dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_LAZY);
    Class idCls = NSClassFromString(@"RBSProcessIdentity");
    Class ctxCls = NSClassFromString(@"RBSLaunchContext");
    Class reqCls = NSClassFromString(@"RBSLaunchRequest");
    if (!idCls || !ctxCls || !reqCls) return NO;
    @try {
        if (![idCls respondsToSelector:@selector(identityForEmbeddedApplicationIdentifier:)]) return NO;
        id identity = [idCls identityForEmbeddedApplicationIdentifier:kTelegramBundleID];
        if (!identity || ![ctxCls respondsToSelector:@selector(contextWithIdentity:)]) return NO;
        id ctx = [ctxCls contextWithIdentity:identity];
        id req = [(RBSLaunchRequest *)[reqCls alloc] initWithContext:ctx];
        if (req && [req respondsToSelector:@selector(execute:)]) {
            NSError *err = nil;
            BOOL ok = [(RBSLaunchRequest *)req execute:&err];
            NSLog(@"[TGKeepCamTweak] RBSLaunchRequest fallback ok=%d err=%@", ok ? 1 : 0, err);
            return ok;
        }
    } @catch (NSException *e) {
        NSLog(@"[TGKeepCamTweak] RBSLaunchRequest exception: %@", e);
    }
    return NO;
}

static void wakeTelegramInBackgroundIfNeeded(BOOL force) {
    if (!isTgKeepEnabled() || !isAutoWakeEnabled()) {
        return;
    }
    pid_t pid = readTelegramPidIfAlive();
    if (pid > 0) {
        ensureStandbyAssertion();
        return;
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!force && (gWakeInFlight || (now - gLastWakeAttemptTime) < 45.0)) {
        return;
    }
    gLastWakeAttemptTime = now;
    gWakeInFlight = YES;

    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_LAZY);
    Class svcCls = NSClassFromString(@"FBSOpenApplicationService");
    Class optsCls = NSClassFromString(@"FBSOpenApplicationOptions");
    if (svcCls && optsCls && [svcCls respondsToSelector:@selector(serviceWithDefaultShellEndpoint)] && [optsCls respondsToSelector:@selector(optionsWithDictionary:)]) {
        id svc = [svcCls serviceWithDefaultShellEndpoint];
        id opts = [optsCls optionsWithDictionary:@{ @"__ActivateSuspended": @YES }];
        if (svc && [svc respondsToSelector:@selector(openApplication:withOptions:completion:)]) {
            [(FBSOpenApplicationService *)svc openApplication:kTelegramBundleID withOptions:opts completion:^(id process, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    gWakeInFlight = NO;
                    BOOL launched = (error == nil);
                    if (!launched) {
                        NSLog(@"[TGKeepCamTweak] FBSOpenApplicationService error=%@ -> trying RBSLaunchRequest", error);
                        launched = tryRbsLaunchTelegramBackground();
                    }
                    if (launched) {
                        gSbWakeCount++;
                        tgkWriteState("com.tgkeepcam.sb.wake_count", &gTokSbWakeCount, gSbWakeCount);
                        NSLog(@"[TGKeepCamTweak] Auto-wake launched %@ (count=%llu)", kTelegramBundleID, (unsigned long long)gSbWakeCount);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            if (shouldHoldTelegramAssertion()) {
                                ensureStandbyAssertion();
                            }
                        });
                    }
                });
            }];
            return;
        }
    }

    BOOL ok = tryRbsLaunchTelegramBackground();
    gWakeInFlight = NO;
    if (ok) {
        gSbWakeCount++;
        tgkWriteState("com.tgkeepcam.sb.wake_count", &gTokSbWakeCount, gSbWakeCount);
        NSLog(@"[TGKeepCamTweak] Auto-wake launched %@ via RBS (count=%llu)", kTelegramBundleID, (unsigned long long)gSbWakeCount);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (shouldHoldTelegramAssertion()) {
                ensureStandbyAssertion();
            }
        });
    }
}

static void startSpringBoardWatchdog(void) {
    if (gSbWatchdogTimer) return;
    gSbWatchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(
        gSbWatchdogTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
        (uint64_t)(15 * NSEC_PER_SEC),
        2 * NSEC_PER_SEC
    );
    dispatch_source_set_event_handler(gSbWatchdogTimer, ^{
        tgkWriteState("com.tgkeepcam.tweak.sb", &gTokSbPid, (uint64_t)getpid());
        if (isTgKeepEnabled() && isAutoWakeEnabled()) {
            wakeTelegramInBackgroundIfNeeded(NO);
            ensureStandbyAssertion();
        } else if (isTgKeepEnabled() && isTgVideoActive()) {
            ensureStandbyAssertion();
        } else {
            invalidateStandbyAssertion();
        }
        if (gSbVideoCallActive && !isTgVideoActive()) {
            gSbVideoCallActive = NO;
            gSbCallIncoming = NO;
            handlePostCallBlackoutCleanup();
        }
        if (gTgkBlackoutActive) {
            if (!isAnyTgCallActiveInSpringBoard()) {
                gSbCallIncoming = NO;
                handlePostCallBlackoutCleanup();
            } else if (!isTgKeepEnabled() || !isAutoScreenOffEnabled()) {
                gNeedsBrightnessRestoreOnWake = NO;
                restoreTgkBacklight(NO);
            }
        } else if (!isAnyTgCallActiveInSpringBoard()) {
            hideTgkTouchGuardWindow();
        }
    });
    dispatch_resume(gSbWatchdogTimer);
}

%group SpringBoardHooks

%hook SBLockHardwareButton
- (void)buttonDown:(id)arg1 {
    if (!gSimulatingPostCallLock && isTgKeepEnabled() && isAutoScreenOffEnabled() && isAnyTgCallActiveInSpringBoard()) {
        BOOL isPressBegan = YES;
        NSInteger gState = -1;
        if ([arg1 isKindOfClass:[UIGestureRecognizer class]]) {
            UIGestureRecognizerState st = [(UIGestureRecognizer *)arg1 state];
            gState = (NSInteger)st;
            isPressBegan = (st == UIGestureRecognizerStateBegan);
        }
        gConsumedLockPressInCall = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (([[NSDate date] timeIntervalSince1970] - gLastPowerToggleTime) >= 0.75) {
                gConsumedLockPressInCall = NO;
            }
        });
        if (!isPressBegan) {
            return;
        }
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if ((now - gLastPowerToggleTime) < 0.45) {
            return;
        }
        gLastPowerToggleTime = now;
        if (gTgkBlackoutActive) {
            restoreTgkBacklight(YES);
            ensureScreenOnForManualWake();
            NSLog(@"[TGKeepCamTweak] Power button woke screen during call (state=%ld)", (long)gState);
        } else {
            engageTgkBlackoutNow(@"user_lock_button");
            NSLog(@"[TGKeepCamTweak] Power button blacked out screen during call (state=%ld)", (long)gState);
        }
        return;
    }
    gConsumedLockPressInCall = NO;
    if (!gSimulatingPostCallLock) {
        if (gTgkBlackoutActive) {
            gNeedsBrightnessRestoreOnWake = NO;
            restoreTgkBacklight(YES);
            ensureScreenOnForManualWake();
        } else if (gNeedsBrightnessRestoreOnWake) {
            gNeedsBrightnessRestoreOnWake = NO;
            restoreCoreBrightnessOnly();
            NSLog(@"[TGKeepCamTweak] Brightness restored on hardware wake");
        }
    }
    %orig;
}

- (void)singlePress:(id)arg1 {
    if (!gSimulatingPostCallLock && gConsumedLockPressInCall) {
        return;
    }
    %orig;
}

- (void)singlePressUp:(id)arg1 {
    if (!gSimulatingPostCallLock && gConsumedLockPressInCall) {
        return;
    }
    %orig;
}
%end

%hook SBLockHardwareButtonActions
- (void)performInitialButtonDownActions {
    if (!gSimulatingPostCallLock && gConsumedLockPressInCall) {
        return;
    }
    %orig;
}

- (void)performSinglePressAction {
    if (!gSimulatingPostCallLock && gConsumedLockPressInCall) {
        return;
    }
    %orig;
}

- (void)performFinalButtonUpActions {
    if (!gSimulatingPostCallLock && gConsumedLockPressInCall) {
        return;
    }
    %orig;
}
%end

%hook SBHomeHardwareButton
- (void)singlePressUp:(id)arg1 {
    if (gTgkBlackoutActive) {
        gNeedsBrightnessRestoreOnWake = NO;
        restoreTgkBacklight(YES);
        ensureScreenOnForManualWake();
        return;
    }
    if (gNeedsBrightnessRestoreOnWake) {
        gNeedsBrightnessRestoreOnWake = NO;
        restoreCoreBrightnessOnly();
        NSLog(@"[TGKeepCamTweak] Brightness restored on hardware wake");
    }
    %orig;
}
%end

%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    if (gTgkBlackoutActive && isAnyTgCallActiveInSpringBoard() && !gUserManuallyWokeForCurrentCall) {
        %orig;
        applyTgkBacklightWithDuration(0.0f, 0.0f);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gTgkBlackoutActive && isAnyTgCallActiveInSpringBoard() && !gUserManuallyWokeForCurrentCall) {
                applyTgkBacklightWithDuration(0.0f, 0.0f);
            }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gTgkBlackoutActive && isAnyTgCallActiveInSpringBoard() && !gUserManuallyWokeForCurrentCall) {
                applyTgkBacklightWithDuration(0.0f, 0.0f);
            }
        });
        return;
    }
    if (gNeedsBrightnessRestoreOnWake && !gTgkBlackoutActive && !gSimulatingPostCallLock) {
        gNeedsBrightnessRestoreOnWake = NO;
        restoreCoreBrightnessOnly();
        NSLog(@"[TGKeepCamTweak] Brightness restored on screen wake (source=%lld)", source);
    }
    %orig;
}

- (void)setBacklightFactor:(float)factor source:(long long)source {
    if (factor > 0.05f && gTgkBlackoutActive && isAnyTgCallActiveInSpringBoard() && !gUserManuallyWokeForCurrentCall) {
        %orig(0.0f, source);
        applyTgkBacklightWithDuration(0.0f, 0.0f);
        return;
    }
    if (factor > 0.05f && gNeedsBrightnessRestoreOnWake && !gTgkBlackoutActive && !gSimulatingPostCallLock) {
        gNeedsBrightnessRestoreOnWake = NO;
        restoreCoreBrightnessOnly();
        NSLog(@"[TGKeepCamTweak] Brightness restored on factor wake (source=%lld)", source);
    }
    %orig;
}
%end

%hook FBScene
- (void)updateSettings:(id)settings withTransitionContext:(id)context completion:(id)completion {
    id selfObj = (id)self;
    if (shouldKeepTelegramAwake() && [selfObj respondsToSelector:@selector(identifier)]) {
        NSString *ident = [(id<TGKPrivateHelpers>)selfObj identifier];
        if ([ident isKindOfClass:[NSString class]] && [ident containsString:kTelegramBundleID]) {
            if ([settings respondsToSelector:@selector(setForeground:)]) {
                [(id<TGKPrivateHelpers>)settings setForeground:YES];
            }
            if ([settings respondsToSelector:@selector(setOccluded:)]) {
                [(id<TGKPrivateHelpers>)settings setOccluded:NO];
            }
            if ([settings respondsToSelector:@selector(setUnderLock:)]) {
                [(id<TGKPrivateHelpers>)settings setUnderLock:NO];
            }
            if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
                [(id<TGKPrivateHelpers>)settings setDeactivationReasons:0];
            }
        }
    }
    %orig;
}

- (void)updateSettingsWithBlock:(TGKSceneUpdateBlock)block {
    id selfObj = (id)self;
    if (shouldKeepTelegramAwake() && block && [selfObj respondsToSelector:@selector(identifier)]) {
        NSString *ident = [(id<TGKPrivateHelpers>)selfObj identifier];
        if ([ident isKindOfClass:[NSString class]] && [ident containsString:kTelegramBundleID]) {
            TGKSceneUpdateBlock wrapped = ^(id mutableSettings) {
                block(mutableSettings);
                if ([mutableSettings respondsToSelector:@selector(setForeground:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setForeground:YES];
                }
                if ([mutableSettings respondsToSelector:@selector(setOccluded:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setOccluded:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setUnderLock:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setUnderLock:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setDeactivationReasons:0];
                }
            };
            %orig(wrapped);
            return;
        }
    }
    %orig;
}

- (void)updateSettingsWithTransitionBlock:(TGKSceneTransitionBlock)block {
    id selfObj = (id)self;
    if (shouldKeepTelegramAwake() && block && [selfObj respondsToSelector:@selector(identifier)]) {
        NSString *ident = [(id<TGKPrivateHelpers>)selfObj identifier];
        if ([ident isKindOfClass:[NSString class]] && [ident containsString:kTelegramBundleID]) {
            TGKSceneTransitionBlock wrapped = ^id(id mutableSettings) {
                id ctx = block(mutableSettings);
                if ([mutableSettings respondsToSelector:@selector(setForeground:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setForeground:YES];
                }
                if ([mutableSettings respondsToSelector:@selector(setOccluded:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setOccluded:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setUnderLock:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setUnderLock:NO];
                }
                if ([mutableSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
                    [(id<TGKPrivateHelpers>)mutableSettings setDeactivationReasons:0];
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

#pragma mark - Mediaserverd Camera Keep-Alive Hooks

static BOOL isTelegramMonitor(id obj) {
    if (!obj) return NO;
    @try {
        if ([obj respondsToSelector:@selector(applicationID)]) {
            NSString *appID = [(id<TGKPrivateHelpers>)obj applicationID];
            if ([appID isKindOfClass:[NSString class]] && [appID isEqualToString:kTelegramBundleID]) {
                return YES;
            }
        }
        id client = [obj valueForKey:@"_client"];
        if (client && [client respondsToSelector:@selector(applicationID)]) {
            NSString *appID = [(id<TGKPrivateHelpers>)client applicationID];
            if ([appID isKindOfClass:[NSString class]] && [appID isEqualToString:kTelegramBundleID]) {
                return YES;
            }
        }
    } @catch (NSException *e) {}
    return NO;
}

static const void *kTGKReachedForegroundKey = &kTGKReachedForegroundKey;
static const void *kTGKLoggedSkipKey = &kTGKLoggedSkipKey;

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
    return [objc_getAssociatedObject(obj, kTGKReachedForegroundKey) boolValue];
}

static void markMonitorReachedForeground(id obj) {
    objc_setAssociatedObject(obj, kTGKReachedForegroundKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static int getNativeForegroundAppState(void) {
    static int cached = -1;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = %c(FigCaptureClientSessionMonitor);
        if (cls && [cls respondsToSelector:@selector(_applicationStateForBKSApplicationState:clientType:)]) {
            cached = [cls _applicationStateForBKSApplicationState:8 clientType:1];
        } else if (cls && [cls respondsToSelector:@selector(_applicationStateForBKSApplicationState:clientType:applicationID:)]) {
            cached = [cls _applicationStateForBKSApplicationState:8 clientType:1 applicationID:kTelegramBundleID];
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
    if (isTgKeepEnabled() && isTgVideoActive() && [appID isKindOfClass:[NSString class]] && [appID isEqualToString:kTelegramBundleID]) {
        recordMsHit();
        return %orig(8, clientType, appID);
    }
    return %orig;
}

- (int)applicationState {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        int fg = getNativeForegroundAppState();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            return fg;
        }
    }
    return %orig;
}

- (int)_resolveApplicationState {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        int fg = getNativeForegroundAppState();
        if (fg >= 0) return fg;
    }
    return %orig;
}

- (void)_handleApplicationStateChange:(unsigned int)state {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        %orig(8);
        return;
    }
    %orig;
}

- (void)_handleBKSApplicationStateChange:(uintptr_t)state {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        int fg = getNativeForegroundAppState();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            recordMsHit();
            return;
        }
    }
    %orig;
}

- (void)_updateClientStateCondition:(void *)condition newValue:(id)newValue {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        int fg = getNativeForegroundAppState();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            if (!objc_getAssociatedObject(self, kTGKLoggedSkipKey)) {
                objc_setAssociatedObject(self, kTGKLoggedSkipKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                NSLog(@"[TGKeepCamTweak] MS hook keeping foreground condition for %@ (fg=%d)", kTelegramBundleID, fg);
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
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        NSLog(@"[TGKeepCamTweak] MS hook suppressed deviceLockState=%d for %@", locked, kTelegramBundleID);
        return;
    }
    %orig;
}

- (void)_handleAudioInterruptionChange:(int)state {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self) && state != 0) {
        recordMsHit();
        NSLog(@"[TGKeepCamTweak] MS hook suppressed audioInterruptionChange=%d for %@", state, kTelegramBundleID);
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayout:(id)layout {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayoutWithForegroundApps:(id)apps layoutState:(int)layoutState {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayoutWithForegroundApps:(id)apps obscuredApps:(id)obscured transitioningApps:(id)trans pipApps:(id)pip {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        recordMsHit();
        return;
    }
    %orig;
}

- (void)layoutMonitor:(id)monitor didUpdateLayoutWithForegroundApps:(id)apps obscuredApps:(id)obscured transitioningApps:(id)trans pipApps:(id)pip siriVisible:(BOOL)siri contactlessUIServiceVisible:(BOOL)contactless {
    if (isTgKeepEnabled() && isTgVideoActive() && isTelegramMonitor(self)) {
        int fg = getNativeForegroundAppState();
        recordMsHit();
        if (fg >= 0 && (hasMonitorReachedForeground(self) || rawMonitorAppState(self) == fg)) {
            markMonitorReachedForeground(self);
            return;
        }
        %orig(monitor, @[kTelegramBundleID], @[], @[], @[], NO, NO);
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
    if (isTgKeepEnabled() && isTgVideoActive()) {
        recordMsHit();
        return NO;
    }
    return %orig;
}

- (BOOL)isOnHomeScreen {
    if (isTgKeepEnabled() && isTgVideoActive()) {
        recordMsHit();
        return NO;
    }
    return %orig;
}

%end

%end

#pragma mark - Telegram App Hooks (Scoped to Active AVCaptureSession)

static void updateTelegramVideoActiveState(BOOL active) {
    tgkWriteState("com.tgkeepcam.tweak.tg", &gTokTgPid, (uint64_t)getpid());
    tgkWriteState("com.tgkeepcam.tg.video_active", &gTokTgVideoActive, active ? 1ULL : 0ULL);
    tgkWriteState("com.tgkeepcam.tg.heartbeat", &gTokTgHeartbeat, active ? (uint64_t)time(NULL) : 0ULL);

    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterPostNotification(
        center,
        active ? CFSTR("com.tgkeepcam.call.active") : CFSTR("com.tgkeepcam.call.ended"),
        NULL,
        NULL,
        true
    );

    dispatch_async(dispatch_get_main_queue(), ^{
        if (active) {
            if (!gTgHeartbeatTimer) {
                gTgHeartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                dispatch_source_set_timer(
                    gTgHeartbeatTimer,
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                    (uint64_t)(15 * NSEC_PER_SEC),
                    2 * NSEC_PER_SEC
                );
                dispatch_source_set_event_handler(gTgHeartbeatTimer, ^{
                    if (hasActiveCaptureSession()) {
                        tgkWriteState("com.tgkeepcam.tweak.tg", &gTokTgPid, (uint64_t)getpid());
                        tgkWriteState("com.tgkeepcam.tg.video_active", &gTokTgVideoActive, 1ULL);
                        tgkWriteState("com.tgkeepcam.tg.heartbeat", &gTokTgHeartbeat, (uint64_t)time(NULL));
                    } else if (gTgHeartbeatTimer) {
                        dispatch_source_cancel(gTgHeartbeatTimer);
                        gTgHeartbeatTimer = nil;
                    }
                });
                dispatch_resume(gTgHeartbeatTimer);
            }
        } else if (gTgHeartbeatTimer) {
            dispatch_source_cancel(gTgHeartbeatTimer);
            gTgHeartbeatTimer = nil;
        }
    });
}

static IMP findOriginalImpForMethod(Class startClass, SEL sel, IMP replacementImp) {
    Class cls = startClass;
    while (cls) {
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) break;
        @synchronized (gSwizzleLock) {
            NSValue *origVal = gOrigMethodImps[[NSValue valueWithPointer:(const void *)m]];
            if (origVal) {
                return (IMP)[origVal pointerValue];
            }
        }
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static void tgk_swizzledAppLifecycle(id self, SEL _cmd, id arg1) {
    if (shouldKeepTelegramAwake()) {
        recordBlockedEvent(NSStringFromSelector(_cmd));
        return;
    }
    IMP orig = findOriginalImpForMethod([self class], _cmd, (IMP)tgk_swizzledAppLifecycle);
    if (orig) {
        ((void (*)(id, SEL, id))orig)(self, _cmd, arg1);
    }
}

static void swizzleLifecycleMethodIfPresent(Class cls, SEL sel) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    @synchronized (gSwizzleLock) {
        if (method_getImplementation(m) == (IMP)tgk_swizzledAppLifecycle) {
            return;
        }
        NSValue *key = [NSValue valueWithPointer:(const void *)m];
        if (!gOrigMethodImps[key]) {
            IMP orig = method_setImplementation(m, (IMP)tgk_swizzledAppLifecycle);
            gOrigMethodImps[key] = [NSValue valueWithPointer:(const void *)orig];
            NSLog(@"[TGKeepCamTweak] Swizzled %@ -%@", NSStringFromClass(cls), NSStringFromSelector(sel));
        }
    }
}

static void swizzleAppDelegateClass(Class cls) {
    swizzleLifecycleMethodIfPresent(cls, @selector(applicationWillResignActive:));
    swizzleLifecycleMethodIfPresent(cls, @selector(applicationDidEnterBackground:));
}

static void swizzleSceneDelegateClass(Class cls) {
    if (!cls || [NSStringFromClass(cls) isEqualToString:@"SceneDelegate"]) return;
    swizzleLifecycleMethodIfPresent(cls, @selector(sceneWillResignActive:));
    swizzleLifecycleMethodIfPresent(cls, @selector(sceneDidEnterBackground:));
}

static NSData *makeSilentWavData48k(void) {
    static NSData *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint32_t sampleRate = 48000;
        uint16_t channels = 1;
        uint16_t bitsPerSample = 16;
        uint32_t dataSize = sampleRate * channels * (bitsPerSample / 8);
        uint32_t chunkSize = 36 + dataSize;
        uint32_t byteRate = sampleRate * channels * (bitsPerSample / 8);
        uint16_t blockAlign = channels * (bitsPerSample / 8);

        NSMutableData *buf = [NSMutableData dataWithCapacity:44 + dataSize];
        void (^appendU32)(uint32_t) = ^(uint32_t v) {
            uint32_t le = OSSwapHostToLittleInt32(v);
            [buf appendBytes:&le length:4];
        };
        void (^appendU16)(uint16_t) = ^(uint16_t v) {
            uint16_t le = OSSwapHostToLittleInt16(v);
            [buf appendBytes:&le length:2];
        };
        [buf appendBytes:"RIFF" length:4];
        appendU32(chunkSize);
        [buf appendBytes:"WAVE" length:4];
        [buf appendBytes:"fmt " length:4];
        appendU32(16);
        appendU16(1);
        appendU16(channels);
        appendU32(sampleRate);
        appendU32(byteRate);
        appendU16(blockAlign);
        appendU16(bitsPerSample);
        [buf appendBytes:"data" length:4];
        appendU32(dataSize);
        [buf increaseLengthBy:dataSize];
        cached = [buf copy];
    });
    return cached;
}

static BOOL isSilentKeeperPlaying(void) {
    if (!gKeeperLock) return NO;
    @synchronized (gKeeperLock) {
        return (gSilentKeeperPlayer != nil && gSilentKeeperPlayer.isPlaying);
    }
}

static void startTelegramSilentKeeper(void) {
    if (!gIsTelegram || !gKeeperLock) return;
    if (!isTgKeepEnabled() || !isAutoWakeEnabled() || hasActiveCaptureSession() || hasActiveCallKitCall()) {
        return;
    }
    @synchronized (gKeeperLock) {
        if (!isTgKeepEnabled() || !isAutoWakeEnabled() || hasActiveCaptureSession() || hasActiveCallKitCall()) {
            return;
        }
        if (gSilentKeeperPlayer && gSilentKeeperPlayer.isPlaying) {
            tgkWriteState("com.tgkeepcam.tg.keeper_active", &gTokTgKeeperActive, 1);
            return;
        }
        gStartingSilentKeeper = YES;
        AVAudioSession *av = [AVAudioSession sharedInstance];
        NSError *catErr = nil;
        NSError *actErr = nil;
        [av setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&catErr];
        [av setActive:YES error:&actErr];

        if (!gSilentKeeperPlayer) {
            NSData *wav = makeSilentWavData48k();
            NSError *plyErr = nil;
            AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithData:wav fileTypeHint:AVFileTypeWAVE error:&plyErr];
            if (!p) {
                gStartingSilentKeeper = NO;
                NSLog(@"[TGKeepCamTweak] Telegram SilentKeeper init error=%@", plyErr);
                tgkWriteState("com.tgkeepcam.tg.keeper_active", &gTokTgKeeperActive, 0);
                return;
            }
            p.numberOfLoops = -1;
            p.volume = 0.0f;
            [p prepareToPlay];
            gSilentKeeperPlayer = p;
        }
        BOOL ok = [gSilentKeeperPlayer play];
        if (!ok) {
            gSilentKeeperPlayer = nil;
            NSData *wav = makeSilentWavData48k();
            NSError *plyErr = nil;
            AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithData:wav fileTypeHint:AVFileTypeWAVE error:&plyErr];
            if (p) {
                p.numberOfLoops = -1;
                p.volume = 0.0f;
                [p prepareToPlay];
                gSilentKeeperPlayer = p;
                ok = [gSilentKeeperPlayer play];
            }
        }
        gStartingSilentKeeper = NO;
        tgkWriteState("com.tgkeepcam.tg.keeper_active", &gTokTgKeeperActive, ok ? 1ULL : 0ULL);
        NSLog(@"[TGKeepCamTweak] Telegram SilentKeeper started=%d err=%@", ok ? 1 : 0, actErr ?: catErr);
    }
}

static void stopTelegramSilentKeeper(void) {
    if (!gIsTelegram || !gKeeperLock) return;
    @synchronized (gKeeperLock) {
        if (gSilentKeeperPlayer) {
            [gSilentKeeperPlayer stop];
            gSilentKeeperPlayer = nil;
            NSLog(@"[TGKeepCamTweak] Telegram SilentKeeper stopped");
        }
        tgkWriteState("com.tgkeepcam.tg.keeper_active", &gTokTgKeeperActive, 0);
    }
}

static void nudgeTelegramMTProtoActive(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gIsTelegram || !isTgKeepEnabled() || !isAutoWakeEnabled() || hasActiveCaptureSession() || hasActiveCallKitCall()) {
            return;
        }
        gPostingSyntheticActive = YES;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        UIApplication *app = [UIApplication sharedApplication];
        [nc postNotificationName:UIApplicationWillEnterForegroundNotification object:app];
        [nc postNotificationName:UIApplicationDidBecomeActiveNotification object:app];
        if (@available(iOS 13.0, *)) {
            if (!gSceneActivatedOnce || gSceneEnteredBackgroundUnblocked ||
                [reason isEqualToString:@"call_ended"] || [reason isEqualToString:@"config_changed"]) {
                for (UIScene *scene in app.connectedScenes) {
                    [nc postNotificationName:UISceneWillEnterForegroundNotification object:scene];
                    [nc postNotificationName:UISceneDidActivateNotification object:scene];
                    id del = scene.delegate;
                    if (del) {
                        @try {
                            if ([del respondsToSelector:@selector(sceneWillEnterForeground:)]) {
                                [(id<TGKPrivateHelpers>)del sceneWillEnterForeground:scene];
                            }
                            if ([del respondsToSelector:@selector(sceneDidBecomeActive:)]) {
                                [(id<TGKPrivateHelpers>)del sceneDidBecomeActive:scene];
                            }
                        } @catch (NSException *e) {
                            NSLog(@"[TGKeepCamTweak] Scene nudge exception: %@", e);
                        }
                    }
                }
            }
        }
        gPostingSyntheticActive = NO;
        NSLog(@"[TGKeepCamTweak] MTProto foreground nudge (%@)", reason ?: @"idle");
    });
}

static void schedulePostCallRecoveryInTelegram(NSString *reason) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (hasActiveCaptureSession() || hasActiveCallKitCall()) {
            return;
        }
        if (isTgKeepEnabled() && isAutoWakeEnabled()) {
            startTelegramSilentKeeper();
            nudgeTelegramMTProtoActive(reason);
        }
    });
}

static void startTelegramIdleNudgeTimer(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gTgIdleNudgeTimer) return;
        gTgIdleNudgeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(
            gTgIdleNudgeTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
            (uint64_t)(15 * NSEC_PER_SEC),
            2 * NSEC_PER_SEC
        );
        dispatch_source_set_event_handler(gTgIdleNudgeTimer, ^{
            if (isTgKeepEnabled() && isAutoWakeEnabled() && !hasActiveCaptureSession() && !hasActiveCallKitCall()) {
                if (!isSilentKeeperPlaying()) {
                    NSLog(@"[TGKeepCamTweak] SilentKeeper watchdog restarted");
                    startTelegramSilentKeeper();
                } else {
                    tgkWriteState("com.tgkeepcam.tg.keeper_active", &gTokTgKeeperActive, 1);
                }
                gIdleWatchdogTick++;
                if ((gIdleWatchdogTick % 4) == 0) {
                    nudgeTelegramMTProtoActive(@"periodic");
                }
            }
        });
        dispatch_resume(gTgIdleNudgeTimer);
    });
}

static BOOL shouldBlockNotificationName(NSString *name) {
    if (!name || !gIsTelegram || gPostingSyntheticActive) return NO;
    if (isTgKeepEnabled() && hasActiveCaptureSession() &&
        [name isEqualToString:AVCaptureSessionWasInterruptedNotification]) {
        return YES;
    }
    if (!shouldKeepTelegramAwake()) return NO;
    if ([name isEqualToString:UIApplicationWillResignActiveNotification] ||
        [name isEqualToString:UIApplicationDidEnterBackgroundNotification] ||
        [name isEqualToString:UIApplicationProtectedDataWillBecomeUnavailable]) {
        return YES;
    }
    if (@available(iOS 13.0, *)) {
        if ([name isEqualToString:UISceneWillDeactivateNotification] ||
            [name isEqualToString:UISceneDidEnterBackgroundNotification]) {
            return YES;
        }
    }
    return NO;
}

%group TelegramHooks

%hook AVCaptureSession

- (void)startRunning {
    stopTelegramSilentKeeper();
    NSUInteger countAfter = 0;
    @synchronized (gCaptureLock) {
        [gActiveCaptureSessions addObject:self];
        countAfter = gActiveCaptureSessions.allObjects.count;
    }
    updateTelegramVideoActiveState(YES);
    NSLog(@"[TGKeepCamTweak] AVCaptureSession startRunning sessions=%lu", (unsigned long)countAfter);
    %orig;
}

- (void)stopRunning {
    %orig;
    NSUInteger remaining = 0;
    @synchronized (gCaptureLock) {
        [gActiveCaptureSessions removeObject:self];
        remaining = gActiveCaptureSessions.allObjects.count;
    }
    if (remaining == 0) {
        updateTelegramVideoActiveState(NO);
        schedulePostCallRecoveryInTelegram(@"capture_stopped");
    }
    NSLog(@"[TGKeepCamTweak] AVCaptureSession stopRunning remaining=%lu", (unsigned long)remaining);
}

- (void)_handleNotification:(NSNotification *)note {
    if (isTgKeepEnabled() && hasActiveCaptureSession() && note && [note.name containsString:@"Interrupted"]) {
        recordBlockedEvent(note.name);
        return;
    }
    %orig;
}

%end

%hook RTCCameraVideoCapturer

- (void)handleCaptureSessionInterrupted:(id)note {
    if (isTgKeepEnabled() && hasActiveCaptureSession()) {
        recordBlockedEvent(@"RTCCameraVideoCapturerInterrupted");
        return;
    }
    %orig;
}

%end

%hook CXProvider

- (void)reportNewIncomingCallWithUUID:(NSUUID *)UUID update:(id)update completion:(void (^)(NSError *error))completion {
    markCallKitUUIDActive(UUID);
    stopTelegramSilentKeeper();
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.tgkeepcam.call.incoming"), NULL, NULL, true);
    NSLog(@"[TGKeepCamTweak] CXProvider reportNewIncomingCall uuid=%@", UUID.UUIDString ?: @"nil");
    void (^wrapped)(NSError *error) = ^(NSError *error) {
        if (error != nil) {
            markCallKitUUIDEnded(UUID);
            if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
                updateTelegramVideoActiveState(NO);
            }
            schedulePostCallRecoveryInTelegram(@"incoming_call_error");
        }
        if (completion) {
            completion(error);
        }
    };
    %orig(UUID, update, wrapped);
}

- (void)reportCallWithUUID:(NSUUID *)UUID endedAtDate:(NSDate *)dateEnded reason:(NSInteger)endedReason {
    NSLog(@"[TGKeepCamTweak] CXProvider reportCallEnded uuid=%@ reason=%ld", UUID.UUIDString ?: @"nil", (long)endedReason);
    markCallKitUUIDEnded(UUID);
    %orig;
    if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
        updateTelegramVideoActiveState(NO);
    }
    schedulePostCallRecoveryInTelegram(@"call_ended");
}

%end

%hook CXEndCallAction

- (void)fulfill {
    NSLog(@"[TGKeepCamTweak] CXEndCallAction fulfill");
    NSUUID *u = [self respondsToSelector:@selector(callUUID)] ? [self callUUID] : nil;
    markCallKitUUIDEnded(u);
    %orig;
    if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
        updateTelegramVideoActiveState(NO);
    }
    schedulePostCallRecoveryInTelegram(@"end_action");
}

- (void)fulfillWithDateEnded:(NSDate *)dateEnded {
    NSLog(@"[TGKeepCamTweak] CXEndCallAction fulfillWithDateEnded");
    NSUUID *u = [self respondsToSelector:@selector(callUUID)] ? [self callUUID] : nil;
    markCallKitUUIDEnded(u);
    %orig;
    if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
        updateTelegramVideoActiveState(NO);
    }
    schedulePostCallRecoveryInTelegram(@"end_action_dated");
}

- (void)fail {
    NSLog(@"[TGKeepCamTweak] CXEndCallAction fail");
    NSUUID *u = [self respondsToSelector:@selector(callUUID)] ? [self callUUID] : nil;
    markCallKitUUIDEnded(u);
    %orig;
    if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
        updateTelegramVideoActiveState(NO);
    }
    schedulePostCallRecoveryInTelegram(@"end_action_fail");
}

%end

%hook CXAnswerCallAction

- (void)fail {
    NSLog(@"[TGKeepCamTweak] CXAnswerCallAction fail");
    NSUUID *u = [self respondsToSelector:@selector(callUUID)] ? [self callUUID] : nil;
    markCallKitUUIDEnded(u);
    %orig;
    schedulePostCallRecoveryInTelegram(@"answer_fail");
}

%end

%hook AVAudioSession

- (BOOL)setActive:(BOOL)active error:(NSError **)outError {
    BOOL ok = %orig;
    if (!active && !gStartingSilentKeeper && isTgKeepEnabled() && isAutoWakeEnabled()) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
                startTelegramSilentKeeper();
            }
        });
    }
    return ok;
}

- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)outError {
    BOOL ok = %orig;
    if (!active && !gStartingSilentKeeper && isTgKeepEnabled() && isAutoWakeEnabled()) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!hasActiveCaptureSession() && !hasActiveCallKitCall()) {
                startTelegramSilentKeeper();
            }
        });
    }
    return ok;
}

%end

%hook SceneDelegate

- (void)sceneWillResignActive:(UIScene *)scene {
    if (shouldKeepTelegramAwake()) {
        recordBlockedEvent(@"SceneDelegate.sceneWillResignActive:");
        return;
    }
    %orig;
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
    if (shouldKeepTelegramAwake()) {
        recordBlockedEvent(@"SceneDelegate.sceneDidEnterBackground:");
        return;
    }
    gSceneEnteredBackgroundUnblocked = YES;
    %orig;
}

- (void)sceneWillEnterForeground:(UIScene *)scene {
    gSceneActivatedOnce = YES;
    gSceneEnteredBackgroundUnblocked = NO;
    %orig;
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    gSceneActivatedOnce = YES;
    gSceneEnteredBackgroundUnblocked = NO;
    %orig;
}

%end

%hook MTProto

- (void)pause {
    if (shouldKeepTelegramAwake()) {
        recordBlockedEvent(@"MTProto.pause");
        return;
    }
    %orig;
}

- (BOOL)isPaused {
    if (shouldKeepTelegramAwake()) {
        return NO;
    }
    return %orig;
}

- (void)setShouldStayConnected:(BOOL)shouldStay {
    if (shouldKeepTelegramAwake() && !shouldStay) {
        %orig(YES);
        return;
    }
    %orig;
}

%end

%hook UIApplication

- (UIApplicationState)applicationState {
    if (shouldKeepTelegramAwake()) {
        return UIApplicationStateActive;
    }
    return %orig;
}

- (BOOL)isProtectedDataAvailable {
    if (shouldKeepTelegramAwake()) {
        return YES;
    }
    return %orig;
}

- (void)setDelegate:(id<UIApplicationDelegate>)delegate {
    if (delegate) {
        swizzleAppDelegateClass([delegate class]);
    }
    %orig;
}

%end

%hook UIScene

- (instancetype)initWithSession:(UISceneSession *)session connectionOptions:(UISceneConnectionOptions *)connectionOptions {
    id res = %orig;
    if (res && [res delegate]) {
        swizzleSceneDelegateClass([[res delegate] class]);
    }
    return res;
}

- (UISceneActivationState)activationState {
    if (shouldKeepTelegramAwake()) {
        return UISceneActivationStateForegroundActive;
    }
    return %orig;
}

- (void)setDelegate:(id<UISceneDelegate>)delegate {
    if (delegate) {
        swizzleSceneDelegateClass([delegate class]);
    }
    %orig;
}

%end

%hook NSNotificationCenter

- (void)postNotification:(NSNotification *)notification {
    if (notification && shouldBlockNotificationName(notification.name)) {
        recordBlockedEvent(notification.name);
        return;
    }
    %orig;
}

- (void)postNotificationName:(NSNotificationName)aName object:(id)anObject {
    if (shouldBlockNotificationName(aName)) {
        recordBlockedEvent(aName);
        return;
    }
    %orig;
}

- (void)postNotificationName:(NSNotificationName)aName object:(id)anObject userInfo:(NSDictionary *)aUserInfo {
    if (shouldBlockNotificationName(aName)) {
        recordBlockedEvent(aName);
        return;
    }
    %orig;
}

%end

%end

#pragma mark - Darwin Notification Handlers & Constructor

static void handleDarwinNotification(
    CFNotificationCenterRef center,
    void *observer,
    CFStringRef name,
    const void *object,
    CFDictionaryRef userInfo
) {
    NSString *eventName = (__bridge NSString *)name;
    if ([eventName isEqualToString:@"com.tgkeepcam.ping"]) {
        if (gIsSpringBoard) {
            gSbPingCount++;
            tgkWriteState("com.tgkeepcam.tweak.sb", &gTokSbPid, (uint64_t)getpid());
            tgkWriteState("com.tgkeepcam.sb.ping", &gTokSbPing, gSbPingCount);
        } else if (gIsMediaserverd) {
            gMsPingCount++;
            tgkWriteState("com.tgkeepcam.tweak.ms", &gTokMsPid, (uint64_t)getpid());
            tgkWriteState("com.tgkeepcam.ms.ping", &gTokMsPing, gMsPingCount);
        } else if (gIsTelegram) {
            gTgPingCount++;
            tgkWriteState("com.tgkeepcam.tweak.tg", &gTokTgPid, (uint64_t)getpid());
            tgkWriteState("com.tgkeepcam.tg.ping", &gTokTgPing, gTgPingCount);
        }
        return;
    }

    if (gIsSpringBoard) {
        if ([eventName isEqualToString:@"com.tgkeepcam.config.changed"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL enabled = isTgKeepEnabled();
                BOOL autoWake = isAutoWakeEnabled();
                BOOL autoScr = isAutoScreenOffEnabled();
                savePersistedPrefs(enabled, autoWake, autoScr);
                NSLog(@"[TGKeepCamTweak] Config synced in SpringBoard: enabled=%d autoWake=%d autoScreenOff=%d", enabled ? 1 : 0, autoWake ? 1 : 0, autoScr ? 1 : 0);
                if (!enabled || !autoScr) {
                    gCallGen++;
                    restoreTgkBacklight(NO);
                }
                if (enabled && autoWake) {
                    wakeTelegramInBackgroundIfNeeded(NO);
                    ensureStandbyAssertion();
                } else if (enabled && isTgVideoActive()) {
                    ensureStandbyAssertion();
                } else {
                    invalidateStandbyAssertion();
                }
            });
        } else if ([eventName isEqualToString:@"com.tgkeepcam.wake_now"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                wakeTelegramInBackgroundIfNeeded(YES);
            });
        } else if ([eventName isEqualToString:@"com.tgkeepcam.call.incoming"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSLog(@"[TGKeepCamTweak] SB recv call.incoming en=%d autoScr=%d", isTgKeepEnabled() ? 1 : 0, isAutoScreenOffEnabled() ? 1 : 0);
                gSbCallIncoming = YES;
                gSbCallIncomingTime = [[NSDate date] timeIntervalSince1970];
                gCallGen++;
                uint64_t expectedGen = gCallGen;
                if (isTgKeepEnabled()) {
                    ensureStandbyAssertion();
                    if (isAutoScreenOffEnabled()) {
                        engageTgkBlackoutNow(@"incoming_call");
                    }
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (expectedGen == gCallGen && !gSbVideoCallActive && !isTgVideoActive()) {
                        gSbCallIncoming = NO;
                        handlePostCallBlackoutCleanup();
                    }
                });
            });
        } else if ([eventName isEqualToString:@"com.tgkeepcam.call.active"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSLog(@"[TGKeepCamTweak] SB recv call.active en=%d autoScr=%d vid=%d", isTgKeepEnabled() ? 1 : 0, isAutoScreenOffEnabled() ? 1 : 0, isTgVideoActive() ? 1 : 0);
                gSbVideoCallActive = YES;
                gSbCallIncoming = NO;
                gCallGen++;
                if (isTgKeepEnabled()) {
                    ensureStandbyAssertion();
                    if (isAutoScreenOffEnabled() && !gUserManuallyWokeForCurrentCall) {
                        engageTgkBlackoutNow(@"call_active");
                    }
                }
            });
        } else if ([eventName isEqualToString:@"com.tgkeepcam.call.ended"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSLog(@"[TGKeepCamTweak] SB recv call.ended blackout=%d manualWake=%d", gTgkBlackoutActive ? 1 : 0, gUserManuallyWokeForCurrentCall ? 1 : 0);
                gSbVideoCallActive = NO;
                gSbCallIncoming = NO;
                gCallGen++;
                handlePostCallBlackoutCleanup();
                if (shouldHoldTelegramAssertion()) {
                    ensureStandbyAssertion();
                } else {
                    invalidateStandbyAssertion();
                }
            });
        }
    } else if (gIsTelegram) {
        if ([eventName isEqualToString:@"com.tgkeepcam.config.changed"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (isTgKeepEnabled() && isAutoWakeEnabled() && !hasActiveCaptureSession() && !hasActiveCallKitCall()) {
                    startTelegramSilentKeeper();
                    nudgeTelegramMTProtoActive(@"config_changed");
                } else {
                    stopTelegramSilentKeeper();
                }
            });
        }
    }
}

%ctor {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    NSString *procName = [[NSProcessInfo processInfo] processName];
    NSLog(@"[TGKeepCamTweak] ctor proc=%@ bundle=%@ pid=%d", procName, bundleID, (int)getpid());

    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.ping"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    if ([procName isEqualToString:@"SpringBoard"] || [bundleID isEqualToString:@"com.apple.springboard"]) {
        gIsSpringBoard = YES;
        BOOL persistedEnabled = YES;
        BOOL persistedWake = YES;
        BOOL persistedScr = YES;
        loadPersistedPrefs(&persistedEnabled, &persistedWake, &persistedScr);
        tgkWriteState("com.tgkeepcam.enabled", &gTokEnabled, persistedEnabled ? 1ULL : 2ULL);
        tgkWriteState("com.tgkeepcam.autowake", &gTokAutoWake, persistedWake ? 1ULL : 2ULL);
        tgkWriteState("com.tgkeepcam.autoscreenoff", &gTokAutoScreenOff, persistedScr ? 1ULL : 2ULL);
        tgkWriteState("com.tgkeepcam.sb.assertion_active", &gTokSbAssertionActive, 0);
        tgkWriteState("com.tgkeepcam.sb.wake_count", &gTokSbWakeCount, 0);
        tgkWriteState("com.tgkeepcam.sb.blackout_active", &gTokSbBlackoutActive, 0);
        tgkWriteState("com.tgkeepcam.tweak.sb", &gTokSbPid, (uint64_t)getpid());
        gSbPingCount = 1;
        tgkWriteState("com.tgkeepcam.sb.ping", &gTokSbPing, gSbPingCount);

        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.config.changed"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.wake_now"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.call.incoming"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.call.active"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.call.ended"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        startSpringBoardWatchdog();
        %init(SpringBoardHooks);
    } else if ([procName isEqualToString:@"mediaserverd"] || [procName isEqualToString:@"cameracaptured"]) {
        gIsMediaserverd = YES;
        dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        tgkWriteState("com.tgkeepcam.tweak.ms", &gTokMsPid, (uint64_t)getpid());
        gMsPingCount = 1;
        tgkWriteState("com.tgkeepcam.ms.ping", &gTokMsPing, gMsPingCount);
        %init(MediaserverdHooks);
    } else if ([bundleID isEqualToString:kTelegramBundleID] || [procName isEqualToString:@"Telegram"]) {
        gIsTelegram = YES;
        dlopen("/System/Library/Frameworks/CallKit.framework/CallKit", RTLD_LAZY);
        gCaptureLock = [[NSObject alloc] init];
        gActiveCaptureSessions = [NSHashTable weakObjectsHashTable];
        gSwizzleLock = [[NSObject alloc] init];
        gOrigMethodImps = [NSMutableDictionary dictionary];
        gKeeperLock = [[NSObject alloc] init];
        gActiveCallUUIDs = [NSMutableSet set];

        tgkWriteState("com.tgkeepcam.tweak.tg", &gTokTgPid, (uint64_t)getpid());
        tgkWriteState("com.tgkeepcam.tg.video_active", &gTokTgVideoActive, 0);
        tgkWriteState("com.tgkeepcam.tg.heartbeat", &gTokTgHeartbeat, 0);
        tgkWriteState("com.tgkeepcam.tg.blocked_events", &gTokTgBlocked, 0);
        tgkWriteState("com.tgkeepcam.tg.keeper_active", &gTokTgKeeperActive, 0);
        gTgPingCount = 1;
        tgkWriteState("com.tgkeepcam.tg.ping", &gTokTgPing, gTgPingCount);

        CFNotificationCenterAddObserver(center, NULL, handleDarwinNotification, CFSTR("com.tgkeepcam.config.changed"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            NSNumber *rawType = note.userInfo[AVAudioSessionInterruptionTypeKey];
            if (rawType && rawType.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (isTgKeepEnabled() && isAutoWakeEnabled() && !hasActiveCaptureSession() && !hasActiveCallKitCall()) {
                        startTelegramSilentKeeper();
                    }
                });
            }
        }];

        if (@available(iOS 13.0, *)) {
            [[NSNotificationCenter defaultCenter] addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
                if ([note.object isKindOfClass:[UIScene class]]) {
                    UIScene *scene = (UIScene *)note.object;
                    if (scene.delegate) {
                        swizzleSceneDelegateClass([scene.delegate class]);
                    }
                }
            }];
            [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
                gSceneActivatedOnce = YES;
                gSceneEnteredBackgroundUnblocked = NO;
                if ([note.object isKindOfClass:[UIScene class]]) {
                    UIScene *scene = (UIScene *)note.object;
                    if (scene.delegate) {
                        swizzleSceneDelegateClass([scene.delegate class]);
                    }
                }
            }];
        }

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            id<UIApplicationDelegate> del = [UIApplication sharedApplication].delegate;
            if (del) {
                swizzleAppDelegateClass([del class]);
            }
            if (@available(iOS 13.0, *)) {
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if (scene.delegate) {
                        swizzleSceneDelegateClass([scene.delegate class]);
                    }
                }
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (isTgKeepEnabled() && isAutoWakeEnabled()) {
                    startTelegramSilentKeeper();
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                nudgeTelegramMTProtoActive(@"launch");
            });
            startTelegramIdleNudgeTimer();
        }];
        %init(TelegramHooks);
    }
}
